import 'dart:typed_data';

/// 8bit -> 7bit packing used by the TransDisk wire protocol.
///
/// Data is emitted as a continuous MSB-first bitstream, 7 bits per character,
/// each char sent as (value & 0x7f) + 0x40 so only bytes 0x40-0xBF appear on
/// the wire. Port of XComm2::SendByte/SendFlush/RecvByte/RecvC (xcom.cpp).
class SevenBitEncoder {
  int _d = 0;
  int _e = 0;

  void init() {
    _d = 0;
    _e = 0;
  }

  /// Packs [a] into the stream, appending output chars (without the 0x40
  /// offset) to [out]. Mirrors SendByte: emits one char normally, two when
  /// the 7-byte group boundary is reached.
  void push(int a, List<int> out) {
    out.add((_d | (a >> (_e + 1))) & 0x7f);
    if (_e < 6) {
      _d = (a << (6 - _e)) & 0x7f;
      _e++;
    } else {
      out.add(a & 0x7f);
      _d = _e = 0;
    }
  }

  /// Flushes a partially filled char, if any. Mirrors SendFlush.
  void flush(List<int> out) {
    if (_e != 0) out.add(_d & 0x7f);
  }
}

/// Decodes the packed stream. Feed it one char at a time via [next]; each
/// call returns the next decoded byte, or null while more input is needed.
///
/// This state machine mirrors RecvByte: chars are consumed lazily from the
/// wire exactly when the decoder needs them, so packet boundaries do not have
/// to align with char boundaries.
class SevenBitDecoder {
  int _d = 0;
  int _e = 0;

  void init() {
    _d = 0;
    _e = 0;
  }

  /// Given the next wire char (already stripped of the 0x40 offset), returns
  /// a decoded byte or null if the decoder needs another char first.
  int? next(int c) {
    if (_e == 0) {
      _d = c << 1;
      _e = 7;
      return null;
    }
    final a = (_d | (c >> (_e - 1))) & 0xff;
    _d = (c << (9 - _e)) & 0xff;
    _e--;
    return a;
  }
}

/// Convenience: encode a full byte list to wire chars (0x40 offset applied).
Uint8List encodeSevenBit(List<int> bytes, {bool flush = true}) {
  final enc = SevenBitEncoder()..init();
  final out = <int>[];
  for (final b in bytes) {
    enc.push(b, out);
  }
  if (flush) enc.flush(out);
  return Uint8List.fromList(out.map((c) => c + 0x40).toList());
}
