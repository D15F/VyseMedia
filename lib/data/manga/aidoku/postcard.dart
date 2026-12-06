import 'dart:convert';
import 'dart:typed_data';

/// Pure-Dart implementation of Rust's `postcard` binary wire format,
/// used by Aidoku v0.7+ (`aidoku-rs`) for passing structs across the WASM boundary.
class PostcardWriter {
  final BytesBuilder _buf = BytesBuilder(copy: false);
  final ByteData _scratch = ByteData(8);

  Uint8List toBytes() => _buf.toBytes();

  void writeBool(bool v) => _buf.addByte(v ? 1 : 0);

  void writeU8(int v) => _buf.addByte(v & 0xFF);

  void writeVarUint(int value) {
    var v = value;
    while (true) {
      if ((v & ~0x7F) == 0) {
        _buf.addByte(v & 0x7F);
        return;
      }
      _buf.addByte((v & 0x7F) | 0x80);
      v >>>= 7;
    }
  }

  void writeVarInt32(int value) {
    final s = value.toSigned(32);
    final zz = ((s << 1) ^ (s >> 31)) & 0xFFFFFFFF;
    writeVarUint(zz);
  }

  void writeVarInt64(int value) {
    // ZigZag encoding for signed 64-bit integer.
    final zz = (value << 1) ^ (value >> 63);
    writeVarUint(zz);
  }

  void writeF32(double v) {
    _scratch.setFloat32(0, v, Endian.little);
    _buf.add(_scratch.buffer.asUint8List(0, 4));
  }

  void writeF64(double v) {
    _scratch.setFloat64(0, v, Endian.little);
    _buf.add(_scratch.buffer.asUint8List(0, 8));
  }

  void writeString(String s) {
    final encoded = utf8.encode(s);
    writeVarUint(encoded.length);
    _buf.add(encoded);
  }

  void writeBytes(List<int> data) {
    writeVarUint(data.length);
    _buf.add(data);
  }

  void writeOption<T>(T? value, void Function(T v) write) {
    if (value == null) {
      _buf.addByte(0);
    } else {
      _buf.addByte(1);
      write(value);
    }
  }

  void writeList<T>(List<T> items, void Function(T item) write) {
    writeVarUint(items.length);
    for (final item in items) {
      write(item);
    }
  }

  void writeStringMap(Map<String, String> map) {
    writeVarUint(map.length);
    for (final e in map.entries) {
      writeString(e.key);
      writeString(e.value);
    }
  }
}

/// Reader for Rust's `postcard` binary wire format.
class PostcardReader {
  final Uint8List bytes;
  final ByteData _view;
  int pos = 0;

  PostcardReader(this.bytes) : _view = ByteData.sublistView(bytes);

  bool get eof => pos >= bytes.length;

  int readU8() => bytes[pos++];

  bool readBool() => bytes[pos++] != 0;

  int readVarUint() {
    var result = 0;
    var shift = 0;
    while (true) {
      final b = bytes[pos++];
      result |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return result;
      shift += 7;
    }
  }

  int readVarInt32() {
    final zz = readVarUint() & 0xFFFFFFFF;
    return ((zz >>> 1) ^ -(zz & 1)).toSigned(32);
  }

  int readVarInt64() {
    final zz = readVarUint();
    return (zz >>> 1) ^ -(zz & 1);
  }

  double readF32() {
    final v = _view.getFloat32(pos, Endian.little);
    pos += 4;
    return v;
  }

  double readF64() {
    final v = _view.getFloat64(pos, Endian.little);
    pos += 8;
    return v;
  }

  String readString() {
    final len = readVarUint();
    final s = utf8.decode(
      Uint8List.sublistView(bytes, pos, pos + len),
      allowMalformed: true,
    );
    pos += len;
    return s;
  }

  Uint8List readBytes() {
    final len = readVarUint();
    final out = Uint8List.fromList(Uint8List.sublistView(bytes, pos, pos + len));
    pos += len;
    return out;
  }

  T? readOption<T>(T Function() read) {
    final tag = bytes[pos++];
    if (tag == 0) return null;
    return read();
  }

  List<T> readList<T>(T Function() read) {
    final len = readVarUint();
    return List<T>.generate(len, (_) => read());
  }

  Map<String, String> readStringMap() {
    final len = readVarUint();
    final out = <String, String>{};
    for (var i = 0; i < len; i++) {
      final k = readString();
      final v = readString();
      out[k] = v;
    }
    return out;
  }
}
