import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:io';

import '../protocol/d88.dart';
import '../protocol/serial_transport.dart';
import '../protocol/transdisk.dart';
import '../protocol/xcomm.dart';

/// Job types matching XDISKWIN2's "Change Mode" menu.
enum JobType { loader88, loader80, romReceive, diskReceive, diskSend }

/// Messages UI -> worker:
///   {'cmd': 'promptReply', 'value': bool}
///   {'cmd': 'cancel'}
/// Messages worker -> UI:
///   {'type': 'log', 'text': String}
///   {'type': 'progress', 'done': int, 'total': int}
///   {'type': 'prompt', 'text': String}   (worker blocks until promptReply)
///   {'type': 'done', 'detail': String}
///   {'type': 'error', 'message': String}
class TransferWorker {
  TransferWorker._();

  static Future<TransferWorker> spawn() async {
    final worker = TransferWorker._();
    worker._commandPort = ReceivePort();
    worker._ready = Completer();
    worker._isolate = await Isolate.spawn(
      _workerMain,
      _WorkerInit(worker._commandPort!.sendPort),
      debugName: 'transfer-worker',
    );
    worker._commandSub = worker._commandPort!.listen(worker._onCommand);
    await worker._ready!.future;
    return worker;
  }

  late Isolate _isolate;
  ReceivePort? _commandPort;
  StreamSubscription? _commandSub;
  Completer<void>? _ready;
  SendPort? _workerPort;
  void Function(Map<String, dynamic> event)? onEvent;
  bool _busy = false;

  bool get busy => _busy;

  void _onCommand(dynamic message) {
    if (message is SendPort) {
      _workerPort = message;
      _ready?.complete();
      _ready = null;
      return;
    }
    if (message is Map) {
      final map = Map<String, dynamic>.from(message);
      if (map['type'] == 'done' || map['type'] == 'error') _busy = false;
      onEvent?.call(map);
    }
  }

  void start(Map<String, dynamic> job) {
    _busy = true;
    _workerPort?.send({'cmd': 'start', 'job': job});
  }

  /// Replies to a pending prompt from the worker.
  void answerPrompt(bool value) {
    _workerPort?.send({'cmd': 'promptReply', 'value': value});
  }

  /// Requests cancellation (checked between tracks/chunks).
  void cancel() {
    _workerPort?.send({'cmd': 'cancel'});
  }

  void dispose() {
    _commandSub?.cancel();
    _commandPort?.close();
    _isolate.kill();
  }
}

class _WorkerInit {
  _WorkerInit(this.replyPort);
  final SendPort replyPort;
}

// --------------------------------------------------------------------------
//  Worker isolate entry point
// --------------------------------------------------------------------------
Future<void> _workerMain(_WorkerInit init) async {
  final commands = ReceivePort();
  init.replyPort.send(commands.sendPort);

  final promptReplies = <Completer<bool>>[];
  var cancelled = false;

  commands.listen((message) {
    if (message is! Map) return;
    switch (message['cmd']) {
      case 'start':
        _runJob(
          init.replyPort,
          Map<String, dynamic>.from(message['job'] as Map),
          promptReplies,
          () => cancelled,
        );
        break;
      case 'promptReply':
        if (promptReplies.isNotEmpty) {
          promptReplies.removeLast().complete(message['value'] == true);
        }
        break;
      case 'cancel':
        cancelled = true;
        break;
    }
  });
}

void _log(SendPort ui, String text) {
  ui.send({'type': 'log', 'text': text});
}

Future<void> _runJob(
  SendPort ui,
  Map<String, dynamic> job,
  List<Completer<bool>> promptReplies,
  bool Function() isCancelled,
) async {
  SerialIo? io;
  try {
    final device = job['device'] as String;
    final baud = job['baud'] as int;
    final verbose = job['verbose'] == true;
    final highSpeed = job['highSpeed'] == true;
    final drive = (job['drive'] as int? ?? 1) - 1; // protocol uses 0-based
    final media = job['media'] as int? ?? -1;
    final type = JobType.values[job['type'] as int];

    _log(ui, 'Port $device, $baud bps connecting');

    Future<bool> prompt(String msg) {
      final c = Completer<bool>();
      promptReplies.add(c);
      ui.send({'type': 'prompt', 'text': msg});
      return c.future;
    }

    void checkCancel() {
      if (isCancelled()) throw TransferAborted();
    }

    void progress(int done, int total) {
      ui.send({'type': 'progress', 'done': done, 'total': total});
      checkCancel();
    }

    if (type == JobType.loader88 || type == JobType.loader80) {
      final payload = job['payload'] as Uint8List;
      io = SerialIo(device,
          baud: type == JobType.loader80 ? 9600 : baud,
          readTimeoutMs: 10000);
      final disk = TransDisk(io, verbose: verbose, progress: progress);
      await disk.sendLoader(payload);
      _log(ui, 'Complete.');
      ui.send({'type': 'done', 'detail': 'Loader transfer complete.'});
      return;
    }

    io = SerialIo(device, baud: baud, readTimeoutMs: 10000);
    final td = TransDisk(
      io,
      verbose: verbose,
      log: (m) => _log(ui, m),
      prompt: prompt,
      progress: progress,
    );
    td.connect(baud: baud, fastRecv: highSpeed);

    switch (type) {
      case JobType.diskReceive:
        final bytes = await td.receiveDisk(drive: drive, media: media);
        checkCancel();
        // Apply title + protect flag like main.cpp does.
        final title = (job['diskTitle'] as String?) ?? '';
        final codes = title.codeUnits;
        for (var i = 0; i < 16 && i < codes.length; i++) {
          bytes[i] = codes[i] & 0xff;
        }
        if (job['writeProtect'] == true) bytes[26] = 0x10;
        final path = job['outputPath'] as String;
        File(path).writeAsBytesSync(bytes);
        _log(ui, 'Complete.');
        ui.send({'type': 'done', 'detail': 'Wrote $path'});
        break;

      case JobType.romReceive:
        final dir = job['outputPath'] as String;
        Directory(dir).createSync(recursive: true);
        final files = await td.receiveRom(dir);
        _log(ui, 'Complete.');
        ui.send({'type': 'done', 'detail': 'Wrote ${files.length} ROM files.'});
        break;

      case JobType.diskSend:
        final fileBytes = job['payload'] as Uint8List;
        final index = job['imageIndex'] as int? ?? 1;
        final offset = D88Image.imageOffset(fileBytes, index);
        if (offset < 0) {
          ui.send({
            'type': 'error',
            'message': 'Specified disk does not exist (image $index).'
          });
          return;
        }
        final image = D88Image.parse(fileBytes, offset);
        await td.sendDisk(drive: drive, image: image);
        _log(ui, 'Complete.');
        ui.send({'type': 'done', 'detail': 'Disk image written.'});
        break;

      default:
        break;
    }
  } on TransferAborted {
    ui.send({'type': 'done', 'detail': 'Aborted.'});
  } on XcommException catch (e) {
    ui.send({'type': 'error', 'message': e.toString()});
  } catch (e) {
    ui.send({'type': 'error', 'message': '$e'});
  } finally {
    io?.close();
  }
}
