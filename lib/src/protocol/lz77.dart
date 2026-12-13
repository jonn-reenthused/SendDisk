import 'dart:typed_data';

/// LZ77 compressor for the TransDisk PC->88 direction.
///
/// Faithful port of cisc's lz77e.cpp (TransDisk 2.0). The 88 side decodes
/// this stream with lz77d.asm, so the bit format must match exactly.
///
/// Format: 2-byte little-endian header (0x8000 | unpackedLength), then a
/// bitstream MSB-first:
///   1 [xx]          literal byte
///   0 [xx] 0        near match, len 3 (xx = low 8 bits of -pos, pos <= 0xff)
///   0 [00]          end of stream
///   0 [xx] 1z1      pos <= 0x200
///   0 [xx] 1y01     pos <= 0x400
///   0 [xx] 1y00z1   pos <= 0x800
///   0 [xx] 1x00y0z1 pos <= 0x1000
///   0 [xx] 1w00x0y0z pos <= 0x2000
/// followed by length: 1/01/001/0001 for len 3-6, 000010/000011 for 7/8,
/// 000000bbb for 9-16, 000001[xx] for len-17.
class Lz77 {
  static const int _dictbits = 13;
  static const int _hashshift = 5;
  static const int _hashbits = _hashshift * 3;
  static const int _dictsize = 1 << _dictbits; // 8192
  static const int _hashsize = 1 << _hashbits; // 32768
  static const int _threshold = 3;
  static const int _searchlen = 272;

  final Int32List _prev = Int32List(_dictsize);
  final Int32List _hash = Int32List(_hashsize);

  late Uint8List _out;
  int _dest = 0;
  int _key = 0;
  int _obit = 0x80;

  void _addHash(int at, int hval) {
    _prev[at & (_dictsize - 1)] = _hash[hval];
    _hash[hval] = at;
  }

  int _matchLen2(Uint8List src, int so, int d, int minmatch, int maxmatch) {
    final mm = minmatch & ~3;
    for (var i = 0; i < mm; i++) {
      if (src[so + i] != src[d + i]) return 0;
    }
    var l = mm;
    while (l < maxmatch && src[so + l] == src[d + l]) {
      l++;
    }
    return l;
  }

  static int _hash3(Uint8List s, int i) =>
      (((s[i] << _hashshift) ^ s[i + 1]) << _hashshift ^ s[i + 2]) &
      (_hashsize - 1);

  static int _hashAdd(int h, int v) =>
      ((h << _hashshift) ^ v) & (_hashsize - 1);

  void _emitBit(int b) {
    if (b != 0) _out[_key] |= _obit;
    _obit >>= 1;
    if (_obit == 0) _flush();
  }

  void _emitChar(int c) {
    _emitBit(1);
    _out[_dest++] = c;
  }

  void _emitLZ(int len, int pos) {
    final r = -pos;
    _emitBit(0);
    _out[_dest++] = r & 0xff;

    if (len == 3 && pos <= 0xff) {
      _emitBit(0);
      return;
    }
    _emitBit(1);
    if (pos <= 0x200) {
      _emitBit(r & 0x100);
      _emitBit(1);
    } else if (pos <= 0x400) {
      _emitBit(r & 0x100);
      _emitBit(0);
      _emitBit(1);
    } else if (pos <= 0x800) {
      _emitBit(r & 0x200);
      _emitBit(0);
      _emitBit(0);
      _emitBit(r & 0x100);
      _emitBit(1);
    } else if (pos <= 0x1000) {
      _emitBit(r & 0x400);
      _emitBit(0);
      _emitBit(0);
      _emitBit(r & 0x200);
      _emitBit(0);
      _emitBit(r & 0x100);
      _emitBit(1);
    } else if (pos <= 0x2000) {
      _emitBit(r & 0x800);
      _emitBit(0);
      _emitBit(0);
      _emitBit(r & 0x400);
      _emitBit(0);
      _emitBit(r & 0x200);
      _emitBit(0);
      _emitBit(r & 0x100);
    } else {
      throw StateError('lz77 encode error: pos $pos');
    }

    for (var i = 3; i <= 6; i++) {
      if (len == i) {
        _emitBit(1);
        return;
      } else {
        _emitBit(0);
      }
    }
    if (len <= 8) {
      _emitBit(1);
      _emitBit(len - 7);
      return;
    }
    _emitBit(0);
    if (len <= 16) {
      _emitBit(0);
      _emitBit((len - 9) & 4);
      _emitBit((len - 9) & 2);
      _emitBit((len - 9) & 1);
    } else {
      _emitBit(1);
      _out[_dest++] = len - 17;
    }
  }

  void _flush() {
    _obit = 0x80;
    if (_dest > _out.length - 0x20) {
      throw StateError('lz77 output buffer overflow');
    }
    _key = _dest++;
    _out[_key] = 0;
  }

  /// Compresses [src] into [out], returning the encoded length.
  /// [out] must be at least 0x4000 bytes (matches the original's buffer).
  int encode(Uint8List src, Uint8List out) {
    final len = src.length;
    _out = out;
    _out[0] = len & 0xff;
    _out[1] = 0x80 | (len >> 8);
    _dest = 2;
    _key = _dest++;
    _out[_key] = 0;
    _obit = 0x80;

    for (var i = 0; i < _dictsize; i++) {
      _prev[i] = -_dictsize;
    }
    for (var i = 0; i < _hashsize; i++) {
      _hash[i] = -_dictsize;
    }

    var lastbest = _threshold - 1;
    var lastmpos = 0;
    var h = 0;
    if (len >= 3) {
      h = _hash3(src, 0);
      _addHash(0, h);
    }

    final srctop = len;
    var s = 1;
    while (s < srctop - 2) {
      var best = _threshold - 1;
      var matchpos = -1;
      final maxmatch =
          (srctop - s < _searchlen) ? srctop - s : _searchlen;

      h = _hashAdd(h, src[s + 2]);
      var p = _hash[h];
      while (s - p < _dictsize) {
        final bi = best + 1;
        // s+bi can equal srctop (one past the end) when best+1 == maxmatch.
        if (s + bi < srctop && src[p + bi] == src[s + bi]) {
          final m = _matchLen2(src, s, p, best, maxmatch);
          if (m > best) {
            best = m;
            matchpos = p;
            if (best >= maxmatch) {
              best = maxmatch;
              break;
            }
          }
        }
        p = _prev[p & (_dictsize - 1)];
      }
      _addHash(s, h);

      if (best < lastbest || lastbest == maxmatch) {
        _emitLZ(lastbest, s - lastmpos - 1);
        s++;
        for (var l = lastbest - 1; l > 0; l--) {
          if (s + 2 < srctop) {
            h = _hashAdd(h, src[s + 2]);
            _addHash(s, h);
          }
          s++;
        }
        lastbest = _threshold - 1;
      } else {
        _emitChar(src[s - 1]);
        lastbest = best;
        lastmpos = matchpos;
        s++;
      }
    }
    if (lastbest >= _threshold) {
      _emitLZ(lastbest, s - lastmpos - 1);
      s += lastbest;
    }
    for (; s <= srctop; s++) {
      _emitChar(src[s - 1]);
    }

    _emitBit(0);
    _out[_dest++] = 0;
    _emitBit(0);

    return _dest;
  }

  /// Decoder for the format produced by [encode]; used by tests and for
  /// verifying round-trips. [src] must start at the bitstream (after the
  /// 2-byte header). Returns the number of bytes written to [dest].
  static int decode(Uint8List dest, Uint8List src, [int srcOff = 0]) {
    var sp = srcOff;
    var dp = 0;
    var bc = 7;
    var bit = src[sp++];

    int getBit() {
      final r = (bit >> bc) & 1;
      if (bc-- == 0) {
        bit = src[sp++];
        bc = 7;
      }
      return r;
    }

    while (true) {
      if (getBit() != 0) {
        dest[dp++] = src[sp++];
      } else {
        var x = -256 | src[sp++];
        int len;

        var y = -1;
        if (getBit() == 0) {
          if ((x & 0xff) != 0) {
            len = 3;
          } else {
            return dp;
          }
        } else {
          y = (y << 1) | getBit();
          if (getBit() == 0) {
            y &= ~2;
            for (var i = 0; i < 3; i++) {
              if (getBit() != 0) break;
              y = (y << 1) | getBit();
            }
          }
          x = (x & 0xff) | (y << 8);
          if (getBit() != 0) {
            len = 3;
          } else if (getBit() != 0) {
            len = 4;
          } else if (getBit() != 0) {
            len = 5;
          } else if (getBit() != 0) {
            len = 6;
          } else if (getBit() != 0) {
            len = 7 + getBit();
          } else if (getBit() == 0) {
            len = getBit();
            len = len * 2 + getBit();
            len = len * 2 + getBit() + 9;
          } else {
            len = src[sp++] + 17;
          }
        }
        for (var l = len; l > 0; l--) {
          dest[dp] = dest[dp + x];
          dp++;
        }
      }
    }
  }
}
