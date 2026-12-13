import 'dart:typed_data';

import 'package:flutter_libserialport/flutter_libserialport.dart';

import 'byte_io.dart';
import 'xcomm.dart';

/// libserialport-backed [ByteIo].
///
/// Mirrors the original's Windows DCB setup: 8N1, hardware handshake
/// (RTS handshake, CTS/DSR honored, DTR asserted) plus XON/XOFF honored on
/// output only (the 88/80 throttles the PC during raw file loads).
class SerialIo implements ByteIo {
  SerialIo(this.deviceName,
      {required int baud, this.readTimeoutMs = 10000}) {
    _port = SerialPort(deviceName);
    if (!_port.openReadWrite()) {
      final err = SerialPort.lastError;
      throw XcommException(
          XcommError.ePort, '$deviceName: ${err?.message ?? 'open failed'}');
    }
    setBaud(baud);
    _port.flush(SerialPortBuffer.both);
  }

  final String deviceName;
  late final SerialPort _port;

  /// Per-read timeout in milliseconds (original uses 1000 at connect,
  /// 10000 afterwards).
  int readTimeoutMs;

  int writeTimeoutMs = 10000;

  @override
  int read() {
    final b = _port.read(1, timeout: readTimeoutMs);
    if (b.isEmpty) return -1;
    return b[0];
  }

  /// Buffered read of up to [n] bytes (used by raw loader streaming, not the
  /// packet layer).
  Uint8List readBytes(int n) => _port.read(n, timeout: readTimeoutMs);

  @override
  void write(List<int> bytes) {
    var data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    var off = 0;
    while (off < data.length) {
      final n = _port.write(Uint8List.sublistView(data, off),
          timeout: writeTimeoutMs);
      if (n <= 0) {
        throw XcommException(XcommError.eConnect, 'sio::write error');
      }
      off += n;
    }
  }

  @override
  void setBaud(int baud) {
    final config = _port.config;
    config
      ..baudRate = baud
      ..bits = 8
      ..parity = SerialPortParity.none
      ..stopBits = 1
      ..xonXoff = SerialPortXonXoff.output
      ..rts = SerialPortRts.flowControl
      ..cts = SerialPortCts.flowControl
      ..dtr = SerialPortDtr.on
      ..dsr = SerialPortDsr.flowControl;
    _port.config = config;
  }

  void flush() => _port.flush(SerialPortBuffer.both);

  void close() {
    if (_port.isOpen) _port.close();
    _port.dispose();
  }

  static List<String> availablePorts() => SerialPort.availablePorts;
}
