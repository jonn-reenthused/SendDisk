/// CRC-16/CCITT (poly 0x1021, init 0xFFFF) as used by the TransDisk protocol.
///
/// Port of xcom.cpp's BuildCRCTable/CalcCRC (cisc, TransDisk 2.0).
class Crc16 {
  static final List<int> _table = _buildTable();

  static List<int> _buildTable() {
    final t = List<int>.filled(0x100, 0);
    for (var i = 0; i < 0x100; i++) {
      var a = i << 8;
      for (var j = 0; j < 8; j++) {
        a = ((a << 1) ^ ((a & 0x8000) != 0 ? 0x1021 : 0)) & 0xffff;
      }
      t[i] = a;
    }
    return t;
  }

  int _crc = 0xffff;

  int get value => _crc;

  void reset() => _crc = 0xffff;

  void update(int data) {
    _crc = ((_crc << 8) ^ _table[(data ^ (_crc >> 8)) & 0xff]) & 0xffff;
  }
}
