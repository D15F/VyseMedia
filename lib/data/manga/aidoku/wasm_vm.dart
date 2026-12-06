import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// Exception thrown when a WebAssembly module traps or fails to parse.
class WasmTrap implements Exception {
  final String message;
  const WasmTrap(this.message);
  @override
  String toString() => 'WasmTrap: $message';
}

/// Host import callback signature.
///
/// Arguments are `int` (for i32/i64) or `double` (for f32/f64).
/// Returns either a `List<Object>` of results (synchronously) or a
/// `Future<List<Object>>` (asynchronously, e.g. for HTTP requests).
typedef WasmHostFunc = FutureOr<List<Object>> Function(
  WasmInstance instance,
  List<Object> args,
);

/// Value type constants in WebAssembly binary format.
abstract final class WasmValType {
  static const int i32 = 0x7F;
  static const int i64 = 0x7E;
  static const int f32 = 0x7D;
  static const int f64 = 0x7C;
}

class WasmFuncType {
  final List<int> params;
  final List<int> results;
  const WasmFuncType(this.params, this.results);
}

class _WasmImport {
  final String module;
  final String name;
  final int kind; // 0=func, 1=table, 2=mem, 3=global
  final int typeIndex;
  const _WasmImport(this.module, this.name, this.kind, this.typeIndex);
}

class _WasmGlobalDef {
  final int valType;
  final bool mutable;
  final Uint8List initExpr;
  const _WasmGlobalDef(this.valType, this.mutable, this.initExpr);
}

class _WasmElemSeg {
  final int tableIndex;
  final Uint8List offsetExpr;
  final List<int> funcIndices;
  const _WasmElemSeg(this.tableIndex, this.offsetExpr, this.funcIndices);
}

class _WasmDataSeg {
  final bool passive;
  final int memIndex;
  final Uint8List? offsetExpr;
  final Uint8List bytes;
  const _WasmDataSeg({
    required this.passive,
    required this.memIndex,
    required this.offsetExpr,
    required this.bytes,
  });
}

class _WasmCodeBody {
  final List<int> localTypes; // excluding params
  final Uint8List code;
  Map<int, _BlockTarget>? _blocks;

  _WasmCodeBody(this.localTypes, this.code);
}

class _BlockTarget {
  final int opcode; // 0x02 block, 0x03 loop, 0x04 if
  final int paramCount;
  final int resultCount;
  final int elsePc; // PC of instruction after else, or -1
  final int endPc; // PC of end opcode
  const _BlockTarget({
    required this.opcode,
    required this.paramCount,
    required this.resultCount,
    required this.elsePc,
    required this.endPc,
  });
}

/// Parsed WebAssembly binary module.
class WasmModule {
  final List<WasmFuncType> types;
  final List<_WasmImport> funcImports;
  final List<int> funcTypeIndices; // local functions only
  final int initialTableSize;
  final int? maxTableSize;
  final int initialMemPages;
  final int? maxMemPages;
  final bool hasMemory;
  final List<_WasmGlobalDef> globals;
  final Map<String, ({int kind, int index})> exports;
  final int? startFuncIndex;
  final List<_WasmElemSeg> elements;
  final List<_WasmCodeBody> codes;
  final List<_WasmDataSeg> dataSegments;

  WasmModule._({
    required this.types,
    required this.funcImports,
    required this.funcTypeIndices,
    required this.initialTableSize,
    required this.maxTableSize,
    required this.initialMemPages,
    required this.maxMemPages,
    required this.hasMemory,
    required this.globals,
    required this.exports,
    required this.startFuncIndex,
    required this.elements,
    required this.codes,
    required this.dataSegments,
  });

  /// Parses a `.wasm` binary buffer.
  factory WasmModule.parse(Uint8List bytes) {
    if (bytes.length < 8 ||
        bytes[0] != 0x00 ||
        bytes[1] != 0x61 ||
        bytes[2] != 0x73 ||
        bytes[3] != 0x6D) {
      throw const WasmTrap('Invalid WASM magic header');
    }
    final r = _BinReader(bytes, 8);
    final types = <WasmFuncType>[];
    final funcImports = <_WasmImport>[];
    final funcTypeIndices = <int>[];
    var initialTableSize = 0;
    int? maxTableSize;
    var initialMemPages = 0;
    int? maxMemPages;
    var hasMemory = false;
    final globals = <_WasmGlobalDef>[];
    final exports = <String, ({int kind, int index})>{};
    int? startFuncIndex;
    final elements = <_WasmElemSeg>[];
    final codes = <_WasmCodeBody>[];
    final dataSegments = <_WasmDataSeg>[];

    while (!r.eof) {
      final secId = r.readByte();
      final secLen = r.readUleb32();
      final secEnd = r.pos + secLen;

      switch (secId) {
        case 0: // Custom
          r.pos = secEnd;
        case 1: // Type
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final form = r.readByte();
            if (form != 0x60) {
              throw WasmTrap('Unsupported type form: 0x${form.toRadixString(16)}');
            }
            final pLen = r.readUleb32();
            final params = List<int>.generate(pLen, (_) => r.readByte());
            final rLen = r.readUleb32();
            final results = List<int>.generate(rLen, (_) => r.readByte());
            types.add(WasmFuncType(params, results));
          }
        case 2: // Import
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final mod = r.readString();
            final name = r.readString();
            final kind = r.readByte();
            switch (kind) {
              case 0: // func
                final typeIdx = r.readUleb32();
                funcImports.add(_WasmImport(mod, name, kind, typeIdx));
              case 1: // table
                r.readByte(); // elemType
                final flags = r.readByte();
                initialTableSize = r.readUleb32();
                if ((flags & 1) != 0) maxTableSize = r.readUleb32();
              case 2: // memory
                hasMemory = true;
                final flags = r.readByte();
                initialMemPages = r.readUleb32();
                if ((flags & 1) != 0) maxMemPages = r.readUleb32();
              case 3: // global
                r.readByte(); // valType
                r.readByte(); // mut
              default:
                throw WasmTrap('Unknown import kind: $kind');
            }
          }
        case 3: // Function
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            funcTypeIndices.add(r.readUleb32());
          }
        case 4: // Table
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            r.readByte(); // elemType (0x70 funcref)
            final flags = r.readByte();
            final min = r.readUleb32();
            final max = (flags & 1) != 0 ? r.readUleb32() : null;
            if (i == 0) {
              initialTableSize = min;
              maxTableSize = max;
            }
          }
        case 5: // Memory
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            hasMemory = true;
            final flags = r.readByte();
            final min = r.readUleb32();
            final max = (flags & 1) != 0 ? r.readUleb32() : null;
            if (i == 0) {
              initialMemPages = min;
              maxMemPages = max;
            }
          }
        case 6: // Global
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final valType = r.readByte();
            final mut = r.readByte() != 0;
            final initExpr = r.readConstExpr();
            globals.add(_WasmGlobalDef(valType, mut, initExpr));
          }
        case 7: // Export
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final name = r.readString();
            final kind = r.readByte();
            final index = r.readUleb32();
            exports[name] = (kind: kind, index: index);
          }
        case 8: // Start
          startFuncIndex = r.readUleb32();
        case 9: // Element
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final flags = r.readUleb32();
            if (flags == 0) {
              final offsetExpr = r.readConstExpr();
              final fCount = r.readUleb32();
              final fIdxs = List<int>.generate(fCount, (_) => r.readUleb32());
              elements.add(_WasmElemSeg(0, offsetExpr, fIdxs));
            } else if (flags == 2) {
              final tableIdx = r.readUleb32();
              final offsetExpr = r.readConstExpr();
              r.readByte(); // elemKind
              final fCount = r.readUleb32();
              final fIdxs = List<int>.generate(fCount, (_) => r.readUleb32());
              elements.add(_WasmElemSeg(tableIdx, offsetExpr, fIdxs));
            } else {
              // Skip passive/declarative element segments.
              r.pos = secEnd;
              break;
            }
          }
        case 10: // Code
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final bodySize = r.readUleb32();
            final bodyEnd = r.pos + bodySize;
            final localGroupCount = r.readUleb32();
            final localTypes = <int>[];
            for (var g = 0; g < localGroupCount; g++) {
              final n = r.readUleb32();
              final t = r.readByte();
              for (var k = 0; k < n; k++) {
                localTypes.add(t);
              }
            }
            final codeBytes = Uint8List.sublistView(bytes, r.pos, bodyEnd);
            codes.add(_WasmCodeBody(localTypes, codeBytes));
            r.pos = bodyEnd;
          }
        case 11: // Data
          final count = r.readUleb32();
          for (var i = 0; i < count; i++) {
            final mode = r.readUleb32();
            if (mode == 0) {
              final offsetExpr = r.readConstExpr();
              final len = r.readUleb32();
              final data = Uint8List.sublistView(bytes, r.pos, r.pos + len);
              r.pos += len;
              dataSegments.add(_WasmDataSeg(
                passive: false,
                memIndex: 0,
                offsetExpr: offsetExpr,
                bytes: data,
              ));
            } else if (mode == 1) {
              final len = r.readUleb32();
              final data = Uint8List.sublistView(bytes, r.pos, r.pos + len);
              r.pos += len;
              dataSegments.add(_WasmDataSeg(
                passive: true,
                memIndex: 0,
                offsetExpr: null,
                bytes: data,
              ));
            } else if (mode == 2) {
              final memIdx = r.readUleb32();
              final offsetExpr = r.readConstExpr();
              final len = r.readUleb32();
              final data = Uint8List.sublistView(bytes, r.pos, r.pos + len);
              r.pos += len;
              dataSegments.add(_WasmDataSeg(
                passive: false,
                memIndex: memIdx,
                offsetExpr: offsetExpr,
                bytes: data,
              ));
            } else {
              throw WasmTrap('Unsupported data segment mode: $mode');
            }
          }
        case 12: // DataCount
          r.pos = secEnd;
        default:
          r.pos = secEnd;
      }
      r.pos = secEnd;
    }

    return WasmModule._(
      types: types,
      funcImports: funcImports,
      funcTypeIndices: funcTypeIndices,
      initialTableSize: initialTableSize,
      maxTableSize: maxTableSize,
      initialMemPages: initialMemPages,
      maxMemPages: maxMemPages,
      hasMemory: hasMemory,
      globals: globals,
      exports: exports,
      startFuncIndex: startFuncIndex,
      elements: elements,
      codes: codes,
      dataSegments: dataSegments,
    );
  }

  /// Instantiates this module with the provided host imports:
  /// `imports[moduleName][fieldName]`.
  Future<WasmInstance> instantiate(
    Map<String, Map<String, WasmHostFunc>> imports,
  ) async {
    final inst = WasmInstance._(this, imports);
    if (startFuncIndex != null) {
      await inst._callFuncIndex(startFuncIndex!, const []);
    }
    return inst;
  }
}

class _CallFrame {
  final int funcIndex;
  final _WasmCodeBody body;
  final Map<int, _BlockTarget> blocks;
  final List<Object> locals;
  final int stackBase;
  final int resultCount;
  final List<_Label> labels;
  int pc;

  _CallFrame({
    required this.funcIndex,
    required this.body,
    required this.blocks,
    required this.locals,
    required this.stackBase,
    required this.resultCount,
    required this.labels,
    this.pc = 0,
  });
}

class _Label {
  final int arity; // values kept when branching to this label
  final int endArity; // values kept when falling through `end`
  final int stackHeight;
  final int targetPc; // loop start or endPc + 1
  final bool isLoop;
  const _Label({
    required this.arity,
    required this.endArity,
    required this.stackHeight,
    required this.targetPc,
    required this.isLoop,
  });
}

/// Live WebAssembly instance with linear memory, globals, table, and execution engine.
class WasmInstance {
  static const int _pageSize = 65536;
  static const int _maxHardPages = 4096; // 256 MB safety cap
  static const int _minInt64 = -9223372036854775808;
  static const int _maxInt64 = 9223372036854775807;

  final WasmModule module;
  final List<WasmHostFunc> _hostFuncs = [];
  final List<Object> _globals = [];
  final List<int> _table = [];
  final List<Uint8List?> _passiveData = [];

  Uint8List _memory = Uint8List(0);
  ByteData _memView = ByteData(0);
  final ByteData _scratch = ByteData(8);

  WasmInstance._(
    this.module,
    Map<String, Map<String, WasmHostFunc>> imports,
  ) {
    // Resolve function imports
    for (final imp in module.funcImports) {
      final fn = imports[imp.module]?[imp.name];
      if (fn == null) {
        throw WasmTrap('Missing host import: ${imp.module}.${imp.name}');
      }
      _hostFuncs.add(fn);
    }

    // Allocate linear memory
    if (module.hasMemory || module.initialMemPages > 0) {
      _memory = Uint8List(module.initialMemPages * _pageSize);
      _memView = ByteData.view(_memory.buffer);
    }

    // Initialize globals
    for (final g in module.globals) {
      _globals.add(_evalConstExpr(g.initExpr));
    }

    // Initialize function table
    _table.addAll(List<int>.filled(module.initialTableSize, -1, growable: true));
    for (final seg in module.elements) {
      final offset = (_evalConstExpr(seg.offsetExpr) as int).toSigned(32);
      if (offset < 0 || offset + seg.funcIndices.length > _table.length) {
        throw const WasmTrap('Element segment out of bounds');
      }
      for (var i = 0; i < seg.funcIndices.length; i++) {
        _table[offset + i] = seg.funcIndices[i];
      }
    }

    // Initialize data segments
    for (final seg in module.dataSegments) {
      if (seg.passive) {
        _passiveData.add(seg.bytes);
      } else {
        _passiveData.add(null);
        final offset = (_evalConstExpr(seg.offsetExpr!) as int).toSigned(32);
        if (offset < 0 || offset + seg.bytes.length > _memory.length) {
          throw const WasmTrap('Data segment out of bounds');
        }
        _memory.setRange(offset, offset + seg.bytes.length, seg.bytes);
      }
    }
  }

  /// Linear memory bytes.
  Uint8List get memory => _memory;

  /// ByteData view of linear memory.
  ByteData get memView => _memView;

  /// Reads a slice from linear memory.
  Uint8List readBytes(int ptr, int len) {
    final p = ptr & 0xFFFFFFFF;
    if (len < 0 || p + len > _memory.length) {
      throw WasmTrap('Memory read out of bounds: ptr=$p len=$len mem=${_memory.length}');
    }
    return Uint8List.fromList(_memory.sublist(p, p + len));
  }

  /// Reads a UTF-8 string from linear memory.
  String readString(int ptr, int len) {
    if (len <= 0) return '';
    return utf8.decode(readBytes(ptr, len), allowMalformed: true);
  }

  /// Writes bytes into linear memory.
  void writeBytes(int ptr, List<int> data) {
    final p = ptr & 0xFFFFFFFF;
    if (p + data.length > _memory.length) {
      throw WasmTrap('Memory write out of bounds: ptr=$p len=${data.length} mem=${_memory.length}');
    }
    _memory.setRange(p, p + data.length, data);
  }

  /// Returns whether an exported function exists.
  bool hasExport(String name) {
    final exp = module.exports[name];
    return exp != null && exp.kind == 0;
  }

  /// Calls an exported WASM function by name.
  Future<List<Object>> call(String exportName, [List<Object> args = const []]) {
    final exp = module.exports[exportName];
    if (exp == null || exp.kind != 0) {
      throw WasmTrap('Exported function not found: $exportName');
    }
    return _callFuncIndex(exp.index, args);
  }

  int _growMemory(int deltaPages) {
    final oldPages = _memory.length ~/ _pageSize;
    if (deltaPages == 0) return oldPages;
    final newPages = oldPages + deltaPages;
    final limit = module.maxMemPages ?? _maxHardPages;
    if (deltaPages < 0 || newPages > limit || newPages > _maxHardPages) {
      return -1;
    }
    final next = Uint8List(newPages * _pageSize);
    next.setRange(0, _memory.length, _memory);
    _memory = next;
    _memView = ByteData.view(_memory.buffer);
    return oldPages;
  }

  Object _evalConstExpr(Uint8List expr) {
    final r = _BinReader(expr, 0);
    Object val = 0;
    while (!r.eof) {
      final op = r.readByte();
      if (op == 0x0B) break;
      switch (op) {
        case 0x41:
          val = r.readSleb32();
        case 0x42:
          val = r.readSleb64();
        case 0x43:
          val = r.readF32();
        case 0x44:
          val = r.readF64();
        case 0x23:
          val = _globals[r.readUleb32()];
        default:
          throw WasmTrap('Unsupported const expr opcode: 0x${op.toRadixString(16)}');
      }
    }
    return val;
  }

  WasmFuncType _funcType(int funcIndex) {
    final importCount = _hostFuncs.length;
    if (funcIndex < importCount) {
      return module.types[module.funcImports[funcIndex].typeIndex];
    }
    return module.types[module.funcTypeIndices[funcIndex - importCount]];
  }

  Map<int, _BlockTarget> _ensureBlocks(_WasmCodeBody body) {
    final existing = body._blocks;
    if (existing != null) return existing;

    final map = <int, _BlockTarget>{};
    final code = body.code;
    final r = _BinReader(code, 0);
    final stack = <({int startPc, int opcode, int pCount, int rCount, int elsePc})>[];

    while (!r.eof) {
      final opPc = r.pos;
      final op = r.readByte();
      switch (op) {
        case 0x02: // block
        case 0x03: // loop
        case 0x04: // if
          final bt = r.readBlockType(module.types);
          stack.add((
            startPc: opPc,
            opcode: op,
            pCount: bt.params,
            rCount: bt.results,
            elsePc: -1,
          ));
        case 0x05: // else
          if (stack.isNotEmpty) {
            final top = stack.removeLast();
            stack.add((
              startPc: top.startPc,
              opcode: top.opcode,
              pCount: top.pCount,
              rCount: top.rCount,
              elsePc: r.pos,
            ));
          }
        case 0x0B: // end
          if (stack.isNotEmpty) {
            final top = stack.removeLast();
            map[top.startPc] = _BlockTarget(
              opcode: top.opcode,
              paramCount: top.pCount,
              resultCount: top.rCount,
              elsePc: top.elsePc,
              endPc: opPc,
            );
          }
        case 0x0C: // br
        case 0x0D: // br_if
        case 0x10: // call
        case 0x20: // local.get
        case 0x21: // local.set
        case 0x22: // local.tee
        case 0x23: // global.get
        case 0x24: // global.set
        case 0x3F: // memory.size
        case 0x40: // memory.grow
          r.readUleb32();
        case 0x0E: // br_table
          final cnt = r.readUleb32();
          for (var i = 0; i <= cnt; i++) {
            r.readUleb32();
          }
        case 0x11: // call_indirect
          r.readUleb32();
          r.readUleb32();
        case 0x1C: // select t*
          final cnt = r.readUleb32();
          r.pos += cnt;
        case 0x28:
        case 0x29:
        case 0x2A:
        case 0x2B:
        case 0x2C:
        case 0x2D:
        case 0x2E:
        case 0x2F:
        case 0x30:
        case 0x31:
        case 0x32:
        case 0x33:
        case 0x34:
        case 0x35:
        case 0x36:
        case 0x37:
        case 0x38:
        case 0x39:
        case 0x3A:
        case 0x3B:
        case 0x3C:
        case 0x3D:
        case 0x3E:
          r.readUleb32(); // align
          r.readUleb32(); // offset
        case 0x41: // i32.const
          r.readSleb32();
        case 0x42: // i64.const
          r.readSleb64();
        case 0x43: // f32.const
          r.pos += 4;
        case 0x44: // f64.const
          r.pos += 8;
        case 0xFC: // prefix: sat trunc / bulk memory
          final sub = r.readUleb32();
          if (sub == 8) {
            r.readUleb32(); // dataidx
            r.readByte(); // memidx
          } else if (sub == 9) {
            r.readUleb32(); // dataidx
          } else if (sub == 10) {
            r.readByte();
            r.readByte();
          } else if (sub == 11) {
            r.readByte();
          }
      }
    }

    body._blocks = map;
    return map;
  }

  _CallFrame _createFrame(int funcIndex, List<Object> args, int stackBase) {
    final importCount = _hostFuncs.length;
    final body = module.codes[funcIndex - importCount];
    final ft = _funcType(funcIndex);
    final locals = List<Object>.filled(
      ft.params.length + body.localTypes.length,
      0,
    );
    for (var i = 0; i < ft.params.length; i++) {
      locals[i] = args[i];
    }
    for (var i = 0; i < body.localTypes.length; i++) {
      final t = body.localTypes[i];
      locals[ft.params.length + i] =
          (t == WasmValType.f32 || t == WasmValType.f64) ? 0.0 : 0;
    }
    final blocks = _ensureBlocks(body);
    return _CallFrame(
      funcIndex: funcIndex,
      body: body,
      blocks: blocks,
      locals: locals,
      stackBase: stackBase,
      resultCount: ft.results.length,
      labels: [
        _Label(
          arity: ft.results.length,
          endArity: ft.results.length,
          stackHeight: stackBase,
          targetPc: body.code.length,
          isLoop: false,
        ),
      ],
    );
  }

  Future<List<Object>> _callFuncIndex(int funcIndex, List<Object> args) async {
    final importCount = _hostFuncs.length;
    if (funcIndex < importCount) {
      final res = _hostFuncs[funcIndex](this, args);
      return res is Future<List<Object>> ? await res : res;
    }

    final stack = <Object>[];
    final frames = <_CallFrame>[_createFrame(funcIndex, args, 0)];
    var steps = 0;

    while (frames.isNotEmpty) {
      final frame = frames.last;
      final code = frame.body.code;
      var pc = frame.pc;

      // Run synchronously until a function return, call, or periodic yield.
      frameLoop:
      while (pc < code.length) {
        if ((++steps & 0x3FFFF) == 0) {
          // Yield periodically to keep UI responsive on long WASM runs.
          frame.pc = pc;
          await Future<void>.delayed(Duration.zero);
        }
        final opPc = pc;
        final op = code[pc++];

        switch (op) {
          // --- Control ---
          case 0x00: // unreachable
            throw WasmTrap('unreachable executed in func ${frame.funcIndex}');
          case 0x01: // nop
            break;
          case 0x02: // block
            pc = _skipBlockType(code, pc);
            final info = frame.blocks[opPc]!;
            frame.labels.add(_Label(
              arity: info.resultCount,
              endArity: info.resultCount,
              stackHeight: stack.length - info.paramCount,
              targetPc: info.endPc + 1,
              isLoop: false,
            ));
          case 0x03: // loop
            pc = _skipBlockType(code, pc);
            final info = frame.blocks[opPc]!;
            frame.labels.add(_Label(
              arity: info.paramCount,
              endArity: info.resultCount,
              stackHeight: stack.length - info.paramCount,
              targetPc: pc,
              isLoop: true,
            ));
          case 0x04: // if
            pc = _skipBlockType(code, pc);
            final info = frame.blocks[opPc]!;
            final cond = (stack.removeLast() as int) & 0xFFFFFFFF;
            if (cond != 0) {
              frame.labels.add(_Label(
                arity: info.resultCount,
                endArity: info.resultCount,
                stackHeight: stack.length - info.paramCount,
                targetPc: info.endPc + 1,
                isLoop: false,
              ));
            } else if (info.elsePc != -1) {
              frame.labels.add(_Label(
                arity: info.resultCount,
                endArity: info.resultCount,
                stackHeight: stack.length - info.paramCount,
                targetPc: info.endPc + 1,
                isLoop: false,
              ));
              pc = info.elsePc;
            } else {
              pc = info.endPc + 1;
            }
          case 0x05: // else (reached at end of then-branch)
            final lbl = frame.labels.removeLast();
            pc = lbl.targetPc;
          case 0x0B: // end
            final lbl = frame.labels.removeLast();
            if (frame.labels.isEmpty) {
              // End of function
              pc = code.length;
              break frameLoop;
            }
            if (stack.length > lbl.stackHeight + lbl.endArity) {
              final results = stack.sublist(stack.length - lbl.endArity);
              stack.length = lbl.stackHeight;
              stack.addAll(results);
            }
          case 0x0C: // br
            final depth = _readUleb32(code, pc);
            pc = _nextPc;
            pc = _branch(frame, stack, depth);
          case 0x0D: // br_if
            final depth = _readUleb32(code, pc);
            pc = _nextPc;
            final cond = (stack.removeLast() as int) & 0xFFFFFFFF;
            if (cond != 0) {
              pc = _branch(frame, stack, depth);
            }
          case 0x0E: // br_table
            final cnt = _readUleb32(code, pc);
            pc = _nextPc;
            final targets = List<int>.filled(cnt + 1, 0);
            for (var i = 0; i <= cnt; i++) {
              targets[i] = _readUleb32(code, pc);
              pc = _nextPc;
            }
            final idx = (stack.removeLast() as int) & 0xFFFFFFFF;
            final depth = idx < cnt ? targets[idx] : targets[cnt];
            pc = _branch(frame, stack, depth);
          case 0x0F: // return
            final rc = frame.resultCount;
            if (rc > 0) {
              final results = stack.sublist(stack.length - rc);
              stack.length = frame.stackBase;
              stack.addAll(results);
            } else {
              stack.length = frame.stackBase;
            }
            frame.labels.clear();
            pc = code.length;
          case 0x10: // call
            final calleeIdx = _readUleb32(code, pc);
            pc = _nextPc;
            frame.pc = pc;
            if (calleeIdx < importCount) {
              final ft = _funcType(calleeIdx);
              final n = ft.params.length;
              final callArgs = n == 0
                  ? const <Object>[]
                  : stack.sublist(stack.length - n);
              stack.length -= n;
              final res = _hostFuncs[calleeIdx](this, callArgs);
              final vals = res is Future<List<Object>> ? await res : res;
              stack.addAll(vals);
            } else {
              final ft = _funcType(calleeIdx);
              final n = ft.params.length;
              final callArgs = n == 0
                  ? const <Object>[]
                  : stack.sublist(stack.length - n);
              stack.length -= n;
              frames.add(_createFrame(calleeIdx, callArgs, stack.length));
              break frameLoop;
            }
          case 0x11: // call_indirect
            final typeIdx = _readUleb32(code, pc);
            pc = _nextPc;
            _readUleb32(code, pc); // tableIdx
            pc = _nextPc;
            final elemIdx = (stack.removeLast() as int) & 0xFFFFFFFF;
            if (elemIdx >= _table.length || _table[elemIdx] < 0) {
              throw WasmTrap('Indirect call out of bounds or uninitialized: $elemIdx');
            }
            final calleeIdx = _table[elemIdx];
            final expected = module.types[typeIdx];
            final actual = _funcType(calleeIdx);
            if (expected.params.length != actual.params.length ||
                expected.results.length != actual.results.length) {
              throw const WasmTrap('Indirect call signature mismatch');
            }
            frame.pc = pc;
            final n = actual.params.length;
            final callArgs = n == 0
                ? const <Object>[]
                : stack.sublist(stack.length - n);
            stack.length -= n;
            if (calleeIdx < importCount) {
              final res = _hostFuncs[calleeIdx](this, callArgs);
              final vals = res is Future<List<Object>> ? await res : res;
              stack.addAll(vals);
            } else {
              frames.add(_createFrame(calleeIdx, callArgs, stack.length));
              break frameLoop;
            }

          // --- Parametric ---
          case 0x1A: // drop
            stack.removeLast();
          case 0x1B: // select
          case 0x1C: // select t*
            if (op == 0x1C) {
              final cnt = _readUleb32(code, pc);
              pc = _nextPc + cnt;
            }
            final c = (stack.removeLast() as int) & 0xFFFFFFFF;
            final v2 = stack.removeLast();
            final v1 = stack.removeLast();
            stack.add(c != 0 ? v1 : v2);

          // --- Variable ---
          case 0x20: // local.get
            final idx = _readUleb32(code, pc);
            pc = _nextPc;
            stack.add(frame.locals[idx]);
          case 0x21: // local.set
            final idx = _readUleb32(code, pc);
            pc = _nextPc;
            frame.locals[idx] = stack.removeLast();
          case 0x22: // local.tee
            final idx = _readUleb32(code, pc);
            pc = _nextPc;
            frame.locals[idx] = stack.last;
          case 0x23: // global.get
            final idx = _readUleb32(code, pc);
            pc = _nextPc;
            stack.add(_globals[idx]);
          case 0x24: // global.set
            final idx = _readUleb32(code, pc);
            pc = _nextPc;
            _globals[idx] = stack.removeLast();

          // --- Memory loads ---
          case 0x28: // i32.load
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt32(ea, Endian.little));
          case 0x29: // i64.load
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt64(ea, Endian.little));
          case 0x2A: // f32.load
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getFloat32(ea, Endian.little));
          case 0x2B: // f64.load
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getFloat64(ea, Endian.little));
          case 0x2C: // i32.load8_s
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt8(ea));
          case 0x2D: // i32.load8_u
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getUint8(ea));
          case 0x2E: // i32.load16_s
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt16(ea, Endian.little));
          case 0x2F: // i32.load16_u
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getUint16(ea, Endian.little));
          case 0x30: // i64.load8_s
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt8(ea));
          case 0x31: // i64.load8_u
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getUint8(ea));
          case 0x32: // i64.load16_s
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt16(ea, Endian.little));
          case 0x33: // i64.load16_u
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getUint16(ea, Endian.little));
          case 0x34: // i64.load32_s
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getInt32(ea, Endian.little));
          case 0x35: // i64.load32_u
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            stack.add(_memView.getUint32(ea, Endian.little));

          // --- Memory stores ---
          case 0x36: // i32.store
            final v = stack.removeLast() as int;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setInt32(ea, v, Endian.little);
          case 0x37: // i64.store
            final v = stack.removeLast() as int;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setInt64(ea, v, Endian.little);
          case 0x38: // f32.store
            final v = stack.removeLast() as double;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setFloat32(ea, v, Endian.little);
          case 0x39: // f64.store
            final v = stack.removeLast() as double;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setFloat64(ea, v, Endian.little);
          case 0x3A: // i32.store8
          case 0x3C: // i64.store8
            final v = stack.removeLast() as int;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setUint8(ea, v & 0xFF);
          case 0x3B: // i32.store16
          case 0x3D: // i64.store16
            final v = stack.removeLast() as int;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setUint16(ea, v & 0xFFFF, Endian.little);
          case 0x3E: // i64.store32
            final v = stack.removeLast() as int;
            final ea = _memAddr(code, pc, stack.removeLast() as int);
            pc = _nextPc;
            _memView.setUint32(ea, v & 0xFFFFFFFF, Endian.little);

          case 0x3F: // memory.size
            _readUleb32(code, pc);
            pc = _nextPc;
            stack.add(_memory.length ~/ _pageSize);
          case 0x40: // memory.grow
            _readUleb32(code, pc);
            pc = _nextPc;
            final delta = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(_growMemory(delta));

          // --- Constants ---
          case 0x41: // i32.const
            stack.add(_readSleb32(code, pc));
            pc = _nextPc;
          case 0x42: // i64.const
            stack.add(_readSleb64(code, pc));
            pc = _nextPc;
          case 0x43: // f32.const
            for (var i = 0; i < 4; i++) {
              _scratch.setUint8(i, code[pc + i]);
            }
            pc += 4;
            stack.add(_scratch.getFloat32(0, Endian.little));
          case 0x44: // f64.const
            for (var i = 0; i < 8; i++) {
              _scratch.setUint8(i, code[pc + i]);
            }
            pc += 8;
            stack.add(_scratch.getFloat64(0, Endian.little));

          // --- i32 comparisons ---
          case 0x45: // i32.eqz
            stack.add(((stack.removeLast() as int) & 0xFFFFFFFF) == 0 ? 1 : 0);
          case 0x46: // i32.eq
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(a == b ? 1 : 0);
          case 0x47: // i32.ne
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(a != b ? 1 : 0);
          case 0x48: // i32.lt_s
            final b = (stack.removeLast() as int).toSigned(32);
            final a = (stack.removeLast() as int).toSigned(32);
            stack.add(a < b ? 1 : 0);
          case 0x49: // i32.lt_u
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(a < b ? 1 : 0);
          case 0x4A: // i32.gt_s
            final b = (stack.removeLast() as int).toSigned(32);
            final a = (stack.removeLast() as int).toSigned(32);
            stack.add(a > b ? 1 : 0);
          case 0x4B: // i32.gt_u
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(a > b ? 1 : 0);
          case 0x4C: // i32.le_s
            final b = (stack.removeLast() as int).toSigned(32);
            final a = (stack.removeLast() as int).toSigned(32);
            stack.add(a <= b ? 1 : 0);
          case 0x4D: // i32.le_u
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(a <= b ? 1 : 0);
          case 0x4E: // i32.ge_s
            final b = (stack.removeLast() as int).toSigned(32);
            final a = (stack.removeLast() as int).toSigned(32);
            stack.add(a >= b ? 1 : 0);
          case 0x4F: // i32.ge_u
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add(a >= b ? 1 : 0);

          // --- i64 comparisons ---
          case 0x50: // i64.eqz
            stack.add((stack.removeLast() as int) == 0 ? 1 : 0);
          case 0x51: // i64.eq
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a == b ? 1 : 0);
          case 0x52: // i64.ne
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a != b ? 1 : 0);
          case 0x53: // i64.lt_s
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a < b ? 1 : 0);
          case 0x54: // i64.lt_u
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a ^ _minInt64) < (b ^ _minInt64) ? 1 : 0);
          case 0x55: // i64.gt_s
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a > b ? 1 : 0);
          case 0x56: // i64.gt_u
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a ^ _minInt64) > (b ^ _minInt64) ? 1 : 0);
          case 0x57: // i64.le_s
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a <= b ? 1 : 0);
          case 0x58: // i64.le_u
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a ^ _minInt64) <= (b ^ _minInt64) ? 1 : 0);
          case 0x59: // i64.ge_s
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a >= b ? 1 : 0);
          case 0x5A: // i64.ge_u
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a ^ _minInt64) >= (b ^ _minInt64) ? 1 : 0);

          // --- f32/f64 comparisons ---
          case 0x5B: // f32.eq
          case 0x61: // f64.eq
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a == b ? 1 : 0);
          case 0x5C: // f32.ne
          case 0x62: // f64.ne
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a != b ? 1 : 0);
          case 0x5D: // f32.lt
          case 0x63: // f64.lt
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a < b ? 1 : 0);
          case 0x5E: // f32.gt
          case 0x64: // f64.gt
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a > b ? 1 : 0);
          case 0x5F: // f32.le
          case 0x65: // f64.le
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a <= b ? 1 : 0);
          case 0x60: // f32.ge
          case 0x66: // f64.ge
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a >= b ? 1 : 0);

          // --- i32 arithmetic ---
          case 0x67: // i32.clz
            stack.add(_clz32((stack.removeLast() as int) & 0xFFFFFFFF));
          case 0x68: // i32.ctz
            stack.add(_ctz32((stack.removeLast() as int) & 0xFFFFFFFF));
          case 0x69: // i32.popcnt
            stack.add(_popcnt32((stack.removeLast() as int) & 0xFFFFFFFF));
          case 0x6A: // i32.add
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a + b).toSigned(32));
          case 0x6B: // i32.sub
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a - b).toSigned(32));
          case 0x6C: // i32.mul
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a * b).toSigned(32));
          case 0x6D: // i32.div_s
            final b = (stack.removeLast() as int).toSigned(32);
            final a = (stack.removeLast() as int).toSigned(32);
            if (b == 0) throw const WasmTrap('i32.div_s by zero');
            if (a == -2147483648 && b == -1) {
              throw const WasmTrap('i32.div_s overflow');
            }
            stack.add((a ~/ b).toSigned(32));
          case 0x6E: // i32.div_u
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            if (b == 0) throw const WasmTrap('i32.div_u by zero');
            stack.add((a ~/ b).toSigned(32));
          case 0x6F: // i32.rem_s
            final b = (stack.removeLast() as int).toSigned(32);
            final a = (stack.removeLast() as int).toSigned(32);
            if (b == 0) throw const WasmTrap('i32.rem_s by zero');
            stack.add(a == -2147483648 && b == -1
                ? 0
                : a.remainder(b).toSigned(32));
          case 0x70: // i32.rem_u
            final b = (stack.removeLast() as int) & 0xFFFFFFFF;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            if (b == 0) throw const WasmTrap('i32.rem_u by zero');
            stack.add((a % b).toSigned(32));
          case 0x71: // i32.and
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a & b).toSigned(32));
          case 0x72: // i32.or
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a | b).toSigned(32));
          case 0x73: // i32.xor
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add((a ^ b).toSigned(32));
          case 0x74: // i32.shl
            final b = (stack.removeLast() as int) & 31;
            final a = stack.removeLast() as int;
            stack.add((a << b).toSigned(32));
          case 0x75: // i32.shr_s
            final b = (stack.removeLast() as int) & 31;
            final a = (stack.removeLast() as int).toSigned(32);
            stack.add((a >> b).toSigned(32));
          case 0x76: // i32.shr_u
            final b = (stack.removeLast() as int) & 31;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add((a >>> b).toSigned(32));
          case 0x77: // i32.rotl
            final b = (stack.removeLast() as int) & 31;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add((((a << b) | (a >>> (32 - b))) & 0xFFFFFFFF).toSigned(32));
          case 0x78: // i32.rotr
            final b = (stack.removeLast() as int) & 31;
            final a = (stack.removeLast() as int) & 0xFFFFFFFF;
            stack.add((((a >>> b) | (a << (32 - b))) & 0xFFFFFFFF).toSigned(32));

          // --- i64 arithmetic ---
          case 0x79: // i64.clz
            stack.add(_clz64(stack.removeLast() as int));
          case 0x7A: // i64.ctz
            stack.add(_ctz64(stack.removeLast() as int));
          case 0x7B: // i64.popcnt
            stack.add(_popcnt64(stack.removeLast() as int));
          case 0x7C: // i64.add
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a + b);
          case 0x7D: // i64.sub
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a - b);
          case 0x7E: // i64.mul
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a * b);
          case 0x7F: // i64.div_s
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            if (b == 0) throw const WasmTrap('i64.div_s by zero');
            if (a == _minInt64 && b == -1) {
              throw const WasmTrap('i64.div_s overflow');
            }
            stack.add(a ~/ b);
          case 0x80: // i64.div_u
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            if (b == 0) throw const WasmTrap('i64.div_u by zero');
            if (a >= 0 && b > 0) {
              stack.add(a ~/ b);
            } else {
              final ua = BigInt.from(a).toUnsigned(64);
              final ub = BigInt.from(b).toUnsigned(64);
              stack.add((ua ~/ ub).toSigned(64).toInt());
            }
          case 0x81: // i64.rem_s
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            if (b == 0) throw const WasmTrap('i64.rem_s by zero');
            stack.add(a == _minInt64 && b == -1 ? 0 : a.remainder(b));
          case 0x82: // i64.rem_u
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            if (b == 0) throw const WasmTrap('i64.rem_u by zero');
            if (a >= 0 && b > 0) {
              stack.add(a % b);
            } else {
              final ua = BigInt.from(a).toUnsigned(64);
              final ub = BigInt.from(b).toUnsigned(64);
              stack.add((ua % ub).toSigned(64).toInt());
            }
          case 0x83: // i64.and
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a & b);
          case 0x84: // i64.or
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a | b);
          case 0x85: // i64.xor
            final b = stack.removeLast() as int;
            final a = stack.removeLast() as int;
            stack.add(a ^ b);
          case 0x86: // i64.shl
            final b = (stack.removeLast() as int) & 63;
            final a = stack.removeLast() as int;
            stack.add(a << b);
          case 0x87: // i64.shr_s
            final b = (stack.removeLast() as int) & 63;
            final a = stack.removeLast() as int;
            stack.add(a >> b);
          case 0x88: // i64.shr_u
            final b = (stack.removeLast() as int) & 63;
            final a = stack.removeLast() as int;
            stack.add(a >>> b);
          case 0x89: // i64.rotl
            final b = (stack.removeLast() as int) & 63;
            final a = stack.removeLast() as int;
            stack.add(b == 0 ? a : ((a << b) | (a >>> (64 - b))));
          case 0x8A: // i64.rotr
            final b = (stack.removeLast() as int) & 63;
            final a = stack.removeLast() as int;
            stack.add(b == 0 ? a : ((a >>> b) | (a << (64 - b))));

          // --- f32 arithmetic ---
          case 0x8B: // f32.abs
            stack.add(_f32((stack.removeLast() as double).abs()));
          case 0x8C: // f32.neg
            stack.add(_f32(-(stack.removeLast() as double)));
          case 0x8D: // f32.ceil
            stack.add(_f32(_ceilF(stack.removeLast() as double)));
          case 0x8E: // f32.floor
            stack.add(_f32(_floorF(stack.removeLast() as double)));
          case 0x8F: // f32.trunc
            stack.add(_f32(_truncF(stack.removeLast() as double)));
          case 0x90: // f32.nearest
            stack.add(_f32(_nearestF(stack.removeLast() as double)));
          case 0x91: // f32.sqrt
            stack.add(_f32(math.sqrt(stack.removeLast() as double)));
          case 0x92: // f32.add
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(a + b));
          case 0x93: // f32.sub
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(a - b));
          case 0x94: // f32.mul
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(a * b));
          case 0x95: // f32.div
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(a / b));
          case 0x96: // f32.min
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(_fmin(a, b)));
          case 0x97: // f32.max
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(_fmax(a, b)));
          case 0x98: // f32.copysign
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_f32(b.isNegative ? -a.abs() : a.abs()));

          // --- f64 arithmetic ---
          case 0x99: // f64.abs
            stack.add((stack.removeLast() as double).abs());
          case 0x9A: // f64.neg
            stack.add(-(stack.removeLast() as double));
          case 0x9B: // f64.ceil
            stack.add(_ceilF(stack.removeLast() as double));
          case 0x9C: // f64.floor
            stack.add(_floorF(stack.removeLast() as double));
          case 0x9D: // f64.trunc
            stack.add(_truncF(stack.removeLast() as double));
          case 0x9E: // f64.nearest
            stack.add(_nearestF(stack.removeLast() as double));
          case 0x9F: // f64.sqrt
            stack.add(math.sqrt(stack.removeLast() as double));
          case 0xA0: // f64.add
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a + b);
          case 0xA1: // f64.sub
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a - b);
          case 0xA2: // f64.mul
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a * b);
          case 0xA3: // f64.div
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(a / b);
          case 0xA4: // f64.min
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_fmin(a, b));
          case 0xA5: // f64.max
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(_fmax(a, b));
          case 0xA6: // f64.copysign
            final b = stack.removeLast() as double;
            final a = stack.removeLast() as double;
            stack.add(b.isNegative ? -a.abs() : a.abs());

          // --- Conversions ---
          case 0xA7: // i32.wrap_i64
            stack.add((stack.removeLast() as int).toSigned(32));
          case 0xA8: // i32.trunc_f32_s
          case 0xAA: // i32.trunc_f64_s
            final v = stack.removeLast() as double;
            if (v.isNaN || v.isInfinite) {
              throw const WasmTrap('invalid float-to-int conversion');
            }
            final t = v.truncateToDouble();
            if (t < -2147483648.0 || t > 2147483647.0) {
              throw const WasmTrap('i32.trunc_s overflow');
            }
            stack.add(t.toInt().toSigned(32));
          case 0xA9: // i32.trunc_f32_u
          case 0xAB: // i32.trunc_f64_u
            final v = stack.removeLast() as double;
            if (v.isNaN || v.isInfinite) {
              throw const WasmTrap('invalid float-to-int conversion');
            }
            final t = v.truncateToDouble();
            if (t < 0.0 || t > 4294967295.0) {
              throw const WasmTrap('i32.trunc_u overflow');
            }
            stack.add(t.toInt().toSigned(32));
          case 0xAC: // i64.extend_i32_s
            stack.add((stack.removeLast() as int).toSigned(32));
          case 0xAD: // i64.extend_i32_u
            stack.add((stack.removeLast() as int) & 0xFFFFFFFF);
          case 0xAE: // i64.trunc_f32_s
          case 0xB0: // i64.trunc_f64_s
            final v = stack.removeLast() as double;
            if (v.isNaN || v.isInfinite) {
              throw const WasmTrap('invalid float-to-int conversion');
            }
            final t = v.truncateToDouble();
            if (t < -9223372036854775808.0 || t >= 9223372036854775808.0) {
              throw const WasmTrap('i64.trunc_s overflow');
            }
            stack.add(t.toInt());
          case 0xAF: // i64.trunc_f32_u
          case 0xB1: // i64.trunc_f64_u
            final v = stack.removeLast() as double;
            if (v.isNaN || v.isInfinite) {
              throw const WasmTrap('invalid float-to-int conversion');
            }
            final t = v.truncateToDouble();
            if (t < 0.0 || t >= 18446744073709551616.0) {
              throw const WasmTrap('i64.trunc_u overflow');
            }
            if (t < 9223372036854775808.0) {
              stack.add(t.toInt());
            } else {
              stack.add((t - 9223372036854775808.0).toInt() ^ _minInt64);
            }
          case 0xB2: // f32.convert_i32_s
            stack.add(_f32((stack.removeLast() as int).toSigned(32).toDouble()));
          case 0xB3: // f32.convert_i32_u
            stack.add(_f32(((stack.removeLast() as int) & 0xFFFFFFFF).toDouble()));
          case 0xB4: // f32.convert_i64_s
            stack.add(_f32((stack.removeLast() as int).toDouble()));
          case 0xB5: // f32.convert_i64_u
            final v = stack.removeLast() as int;
            stack.add(_f32(v >= 0
                ? v.toDouble()
                : BigInt.from(v).toUnsigned(64).toDouble()));
          case 0xB6: // f32.demote_f64
            stack.add(_f32(stack.removeLast() as double));
          case 0xB7: // f64.convert_i32_s
            stack.add((stack.removeLast() as int).toSigned(32).toDouble());
          case 0xB8: // f64.convert_i32_u
            stack.add(((stack.removeLast() as int) & 0xFFFFFFFF).toDouble());
          case 0xB9: // f64.convert_i64_s
            stack.add((stack.removeLast() as int).toDouble());
          case 0xBA: // f64.convert_i64_u
            final v = stack.removeLast() as int;
            stack.add(v >= 0
                ? v.toDouble()
                : BigInt.from(v).toUnsigned(64).toDouble());
          case 0xBB: // f64.promote_f32
            // Already stored as double.
            break;
          case 0xBC: // i32.reinterpret_f32
            _scratch.setFloat32(0, stack.removeLast() as double, Endian.little);
            stack.add(_scratch.getInt32(0, Endian.little));
          case 0xBD: // i64.reinterpret_f64
            _scratch.setFloat64(0, stack.removeLast() as double, Endian.little);
            stack.add(_scratch.getInt64(0, Endian.little));
          case 0xBE: // f32.reinterpret_i32
            _scratch.setInt32(0, stack.removeLast() as int, Endian.little);
            stack.add(_scratch.getFloat32(0, Endian.little));
          case 0xBF: // f64.reinterpret_i64
            _scratch.setInt64(0, stack.removeLast() as int, Endian.little);
            stack.add(_scratch.getFloat64(0, Endian.little));

          // --- Sign extension (0xC0..0xC4) ---
          case 0xC0: // i32.extend8_s
            stack.add((stack.removeLast() as int).toSigned(8));
          case 0xC1: // i32.extend16_s
            stack.add((stack.removeLast() as int).toSigned(16));
          case 0xC2: // i64.extend8_s
            stack.add((stack.removeLast() as int).toSigned(8));
          case 0xC3: // i64.extend16_s
            stack.add((stack.removeLast() as int).toSigned(16));
          case 0xC4: // i64.extend32_s
            stack.add((stack.removeLast() as int).toSigned(32));

          // --- Prefix 0xFC: saturating trunc & bulk memory ---
          case 0xFC:
            final sub = _readUleb32(code, pc);
            pc = _nextPc;
            switch (sub) {
              case 0: // i32.trunc_sat_f32_s
              case 2: // i32.trunc_sat_f64_s
                final v = stack.removeLast() as double;
                if (v.isNaN) {
                  stack.add(0);
                } else if (v >= 2147483647.0) {
                  stack.add(2147483647);
                } else if (v <= -2147483648.0) {
                  stack.add(-2147483648);
                } else {
                  stack.add(v.truncate().toSigned(32));
                }
              case 1: // i32.trunc_sat_f32_u
              case 3: // i32.trunc_sat_f64_u
                final v = stack.removeLast() as double;
                if (v.isNaN || v <= 0.0) {
                  stack.add(0);
                } else if (v >= 4294967295.0) {
                  stack.add(-1);
                } else {
                  stack.add(v.truncate().toSigned(32));
                }
              case 4: // i64.trunc_sat_f32_s
              case 6: // i64.trunc_sat_f64_s
                final v = stack.removeLast() as double;
                if (v.isNaN) {
                  stack.add(0);
                } else if (v >= 9223372036854775808.0) {
                  stack.add(_maxInt64);
                } else if (v <= -9223372036854775808.0) {
                  stack.add(_minInt64);
                } else {
                  stack.add(v.truncate());
                }
              case 5: // i64.trunc_sat_f32_u
              case 7: // i64.trunc_sat_f64_u
                final v = stack.removeLast() as double;
                if (v.isNaN || v <= 0.0) {
                  stack.add(0);
                } else if (v >= 18446744073709551616.0) {
                  stack.add(-1);
                } else if (v < 9223372036854775808.0) {
                  stack.add(v.truncate());
                } else {
                  stack.add((v - 9223372036854775808.0).truncate() ^ _minInt64);
                }
              case 8: // memory.init
                final dataIdx = _readUleb32(code, pc);
                pc = _nextPc;
                pc++; // memIdx
                final len = (stack.removeLast() as int) & 0xFFFFFFFF;
                final src = (stack.removeLast() as int) & 0xFFFFFFFF;
                final dst = (stack.removeLast() as int) & 0xFFFFFFFF;
                final seg = _passiveData[dataIdx];
                if (seg == null) {
                  if (len != 0 || src != 0) {
                    throw const WasmTrap('memory.init on dropped segment');
                  }
                } else {
                  if (src + len > seg.length || dst + len > _memory.length) {
                    throw const WasmTrap('memory.init out of bounds');
                  }
                  _memory.setRange(dst, dst + len, seg, src);
                }
              case 9: // data.drop
                final dataIdx = _readUleb32(code, pc);
                pc = _nextPc;
                _passiveData[dataIdx] = null;
              case 10: // memory.copy
                pc += 2; // dstMem, srcMem
                final len = (stack.removeLast() as int) & 0xFFFFFFFF;
                final src = (stack.removeLast() as int) & 0xFFFFFFFF;
                final dst = (stack.removeLast() as int) & 0xFFFFFFFF;
                if (src + len > _memory.length || dst + len > _memory.length) {
                  throw const WasmTrap('memory.copy out of bounds');
                }
                if (len > 0 && src != dst) {
                  if (dst < src || dst >= src + len) {
                    _memory.setRange(dst, dst + len, _memory, src);
                  } else {
                    final tmp = Uint8List.fromList(_memory.sublist(src, src + len));
                    _memory.setRange(dst, dst + len, tmp);
                  }
                }
              case 11: // memory.fill
                pc += 1; // memIdx
                final len = (stack.removeLast() as int) & 0xFFFFFFFF;
                final val = (stack.removeLast() as int) & 0xFF;
                final dst = (stack.removeLast() as int) & 0xFFFFFFFF;
                if (dst + len > _memory.length) {
                  throw const WasmTrap('memory.fill out of bounds');
                }
                _memory.fillRange(dst, dst + len, val);
              default:
                throw WasmTrap('Unsupported 0xFC opcode: $sub');
            }

          default:
            throw WasmTrap(
              'Unsupported WASM opcode 0x${op.toRadixString(16)} at pc=$opPc in func ${frame.funcIndex}',
            );
        }
      }

      if (identical(frames.last, frame) && pc >= code.length) {
        final rc = frame.resultCount;
        if (rc > 0 && stack.length > frame.stackBase + rc) {
          final results = stack.sublist(stack.length - rc);
          stack.length = frame.stackBase;
          stack.addAll(results);
        } else if (rc == 0) {
          stack.length = frame.stackBase;
        }
        frames.removeLast();
      }
    }

    return stack;
  }

  int _nextPc = 0;

  int _readUleb32(Uint8List code, int pc) {
    var result = 0;
    var shift = 0;
    while (true) {
      final b = code[pc++];
      result |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) break;
      shift += 7;
    }
    _nextPc = pc;
    return result;
  }

  int _readSleb32(Uint8List code, int pc) {
    var result = 0;
    var shift = 0;
    int b;
    do {
      b = code[pc++];
      result |= (b & 0x7F) << shift;
      shift += 7;
    } while ((b & 0x80) != 0);
    if (shift < 32 && (b & 0x40) != 0) {
      result |= (~0 << shift);
    }
    _nextPc = pc;
    return result.toSigned(32);
  }

  int _readSleb64(Uint8List code, int pc) {
    var result = 0;
    var shift = 0;
    int b;
    do {
      b = code[pc++];
      result |= (b & 0x7F) << shift;
      shift += 7;
    } while ((b & 0x80) != 0);
    if (shift < 64 && (b & 0x40) != 0) {
      result |= (-1 << shift);
    }
    _nextPc = pc;
    return result;
  }

  int _skipBlockType(Uint8List code, int pc) {
    final b = code[pc];
    if (b == 0x40 || b == 0x7F || b == 0x7E || b == 0x7D || b == 0x7C) {
      return pc + 1;
    }
    _readSleb32(code, pc);
    return _nextPc;
  }

  int _memAddr(Uint8List code, int pc, int base) {
    _readUleb32(code, pc); // align
    final offset = _readUleb32(code, _nextPc);
    final ea = (base & 0xFFFFFFFF) + offset;
    if (ea < 0 || ea >= _memory.length) {
      throw WasmTrap('Memory access out of bounds: ea=$ea mem=${_memory.length}');
    }
    return ea;
  }

  int _branch(_CallFrame frame, List<Object> stack, int depth) {
    final targetIdx = frame.labels.length - 1 - depth;
    final lbl = frame.labels[targetIdx];
    final results = lbl.arity == 0
        ? const <Object>[]
        : stack.sublist(stack.length - lbl.arity);
    stack.length = lbl.stackHeight;
    stack.addAll(results);
    if (lbl.isLoop) {
      frame.labels.length = targetIdx + 1;
    } else {
      frame.labels.length = targetIdx;
    }
    return lbl.targetPc;
  }

  double _f32(double v) {
    _scratch.setFloat32(0, v, Endian.little);
    return _scratch.getFloat32(0, Endian.little);
  }

  static double _ceilF(double v) =>
      v.isNaN || v.isInfinite || v == 0.0 ? v : v.ceilToDouble();

  static double _floorF(double v) =>
      v.isNaN || v.isInfinite || v == 0.0 ? v : v.floorToDouble();

  static double _truncF(double v) =>
      v.isNaN || v.isInfinite || v == 0.0 ? v : v.truncateToDouble();

  static double _nearestF(double v) {
    if (v.isNaN || v.isInfinite || v == 0.0) return v;
    final f = v.floorToDouble();
    final diff = v - f;
    if (diff < 0.5) return f;
    if (diff > 0.5) return f + 1.0;
    // Tie to even
    return (f % 2.0 == 0.0) ? f : f + 1.0;
  }

  static double _fmin(double a, double b) {
    if (a.isNaN || b.isNaN) return double.nan;
    if (a == 0.0 && b == 0.0) return (a.isNegative || b.isNegative) ? -0.0 : 0.0;
    return a < b ? a : b;
  }

  static double _fmax(double a, double b) {
    if (a.isNaN || b.isNaN) return double.nan;
    if (a == 0.0 && b == 0.0) return (!a.isNegative || !b.isNegative) ? 0.0 : -0.0;
    return a > b ? a : b;
  }

  static int _clz32(int v) {
    if (v == 0) return 32;
    var n = 0;
    var x = v & 0xFFFFFFFF;
    while ((x & 0x80000000) == 0) {
      n++;
      x <<= 1;
    }
    return n;
  }

  static int _ctz32(int v) {
    if (v == 0) return 32;
    var n = 0;
    var x = v & 0xFFFFFFFF;
    while ((x & 1) == 0) {
      n++;
      x >>>= 1;
    }
    return n;
  }

  static int _popcnt32(int v) {
    var x = v & 0xFFFFFFFF;
    var n = 0;
    while (x != 0) {
      x &= x - 1;
      n++;
    }
    return n;
  }

  static int _clz64(int v) {
    if (v == 0) return 64;
    final hi = (v >>> 32) & 0xFFFFFFFF;
    if (hi != 0) return _clz32(hi);
    return 32 + _clz32(v & 0xFFFFFFFF);
  }

  static int _ctz64(int v) {
    if (v == 0) return 64;
    final lo = v & 0xFFFFFFFF;
    if (lo != 0) return _ctz32(lo);
    return 32 + _ctz32((v >>> 32) & 0xFFFFFFFF);
  }

  static int _popcnt64(int v) =>
      _popcnt32(v & 0xFFFFFFFF) + _popcnt32((v >>> 32) & 0xFFFFFFFF);
}

class _BinReader {
  final Uint8List bytes;
  int pos;
  final ByteData _view;

  _BinReader(this.bytes, this.pos) : _view = ByteData.sublistView(bytes);

  bool get eof => pos >= bytes.length;

  int readByte() => bytes[pos++];

  int readUleb32() {
    var res = 0;
    var shift = 0;
    while (true) {
      final b = bytes[pos++];
      res |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) break;
      shift += 7;
    }
    return res;
  }

  int readSleb32() {
    var res = 0;
    var shift = 0;
    int b;
    do {
      b = bytes[pos++];
      res |= (b & 0x7F) << shift;
      shift += 7;
    } while ((b & 0x80) != 0);
    if (shift < 32 && (b & 0x40) != 0) {
      res |= (~0 << shift);
    }
    return res.toSigned(32);
  }

  int readSleb64() {
    var res = 0;
    var shift = 0;
    int b;
    do {
      b = bytes[pos++];
      res |= (b & 0x7F) << shift;
      shift += 7;
    } while ((b & 0x80) != 0);
    if (shift < 64 && (b & 0x40) != 0) {
      res |= (-1 << shift);
    }
    return res;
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
    final len = readUleb32();
    final s = utf8.decode(Uint8List.sublistView(bytes, pos, pos + len));
    pos += len;
    return s;
  }

  ({int params, int results}) readBlockType(List<WasmFuncType> types) {
    final b = bytes[pos];
    if (b == 0x40) {
      pos++;
      return (params: 0, results: 0);
    }
    if (b == 0x7F || b == 0x7E || b == 0x7D || b == 0x7C) {
      pos++;
      return (params: 0, results: 1);
    }
    final typeIdx = readSleb32();
    final ft = types[typeIdx];
    return (params: ft.params.length, results: ft.results.length);
  }

  Uint8List readConstExpr() {
    final start = pos;
    while (!eof) {
      final op = bytes[pos++];
      if (op == 0x0B) break;
      switch (op) {
        case 0x41:
          readSleb32();
        case 0x42:
          readSleb64();
        case 0x43:
          pos += 4;
        case 0x44:
          pos += 8;
        case 0x23:
          readUleb32();
        default:
          throw WasmTrap('Unsupported const expr op 0x${op.toRadixString(16)}');
      }
    }
    return Uint8List.sublistView(bytes, start, pos);
  }
}
