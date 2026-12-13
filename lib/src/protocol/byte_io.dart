/// Minimal blocking byte transport for the TransDisk protocol.
///
/// Implemented by serial_transport.dart (libserialport). Reads return -1 on
/// timeout so the packet layer can apply its own retry policy.
abstract class ByteIo {
  /// Reads a single byte, blocking up to the configured timeout.
  /// Returns 0-255, or -1 on timeout. Throws on hard I/O errors.
  int read();

  /// Writes all bytes. Throws on hard I/O errors.
  void write(List<int> bytes);

  /// Changes the line speed (used for 88->PC burst transfers).
  void setBaud(int baud);
}
