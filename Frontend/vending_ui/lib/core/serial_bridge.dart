import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';
import 'package:vending_ui/core/app_config.dart';
import 'package:vending_ui/core/event_bus.dart';


class SerialBridge {
  SerialBridge({
    required this.portName,
    required this.baudRate,
  });

  final String portName;
  final int baudRate;

  SerialPort? _port;

  bool _listening = false;
  bool _disposed = false;

  /// Port hasil deteksi otomatis (nama COM yang terbukti menjawab PING
  /// dengan identitas firmware vending). Diprioritaskan pada koneksi
  /// berikutnya sehingga tidak perlu scan ulang dari awal.
  String? _activePortName;

  /// Sedang berjalan satu siklus deteksi port (mencegah scan bertumpuk).
  bool _detecting = false;

  /// Waktu paling awal siklus deteksi berikutnya boleh dijalankan
  /// (backoff setelah gagal menemukan ESP32).
  DateTime? _nextDetectAt;

  // ─── Batas waktu deteksi port otomatis ────────────────────────────────────
  /// Batas waktu mencoba SATU port. Mencakup jeda auto-reset ESP32 (~1.2 dtk)
  /// plus waktu menunggu balasan PONG_SMART_VENDING.
  static const Duration _probeTimeout = Duration(seconds: 3);

  /// Batas waktu TOTAL satu siklus deteksi semua port yang tersedia.
  static const Duration _detectTotalTimeout = Duration(seconds: 15);

  /// Jeda menunggu sebelum siklus deteksi diulang saat ESP32 belum ditemukan
  /// (misalnya microcontroller belum dicolokkan).
  static const Duration _detectRetryInterval = Duration(seconds: 10);

  // ─── Public API ───────────────────────────────────────────────────────────

  /// Start listening for lines from the serial/TCP port and forward parsed
  void startListening() {
    if (!_listening) {
      _listening = true;
      _startReadLoop();
    }
  }

  /// Send a drop command and wait for acknowledgement.
  Future<String> dropSlot(String slotCode) async {
    final command = 'DROP_SLOT_$slotCode';

    _ensureConnection();
    _writeLine(command);

    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      final line = _readLine();
      if (line == null) {
        await Future.delayed(const Duration(milliseconds: 50));
        continue;
      }
      final normalized = line.trim().toUpperCase();
      if (normalized == 'SUCCESS_$slotCode') return normalized;
      if (normalized == 'WARNING_NO_DROP_$slotCode') return normalized;
      if (normalized.startsWith('ERROR_')) {
        throw SerialBridgeError('ESP32 menolak perintah: $normalized');
      }
    }
    throw SerialBridgeError(
      'ESP32 tidak mengirim SUCCESS_$slotCode: timeout',
    );
  }

  /// Send a drop command TANPA menunggu konfirmasi IR/ACK dari ESP32.
  /// Dipakai setelah pembayaran diterima: mesin tetap men-drop produk,
  /// sementara aplikasi langsung memproses stok.
  void sendDropCommand(String slotCode) {
    _ensureConnection();
    _writeLine('DROP_SLOT_$slotCode');
  }

  /// Send a test command to the ESP32 (DETECT, ACCEPT, CANCEL, KEY_0…9).
  void sendTestInput(String inputName) {
    _ensureConnection();
    final command = 'TEST_${inputName.toUpperCase()}';
    _writeLine(command);
  }

  void close() {
    _disposed = true;
    _listening = false;

    // Close serial port
    _port?.close();
    _port?.dispose();
    _port = null;

  }

  // ─── Connection Management ────────────────────────────────────────────────

  void _ensureConnection() {
    if (_port != null && _port!.isOpen) return;

    // Port hasil deteksi otomatis diprioritaskan, lalu port konfigurasi manual.
    final target = _activePortName ?? (portName.isEmpty ? null : portName);

    if (target == null) {
      // Belum ada port yang dikenal → read-loop akan menjalankan deteksi.
      throw SerialBridgeError(
        'ESP32 belum terhubung; deteksi port otomatis sedang berjalan',
      );
    }

    try {
      _openPort(target);
    } catch (_) {
      // Port konfigurasi ternyata salah/tidak ada → minta deteksi otomatis.
      _activePortName = null;
      _nextDetectAt = null;
      rethrow;
    }
  }

  void _openPort(String name) {
    try {
      _port = SerialPort(name);
      final open = _port!.openReadWrite();
      if (!open) {
        throw SerialBridgeError('Tidak dapat membuka serial port $name');
      }
      final config = SerialPortConfig()
        ..baudRate = baudRate
        ..bits = 8
        ..stopBits = 1
        ..parity = SerialPortParity.none;
      _port!.config = config;
    } catch (e) {
      _port?.dispose();
      _port = null;
      throw SerialBridgeError('Gagal membuka serial port: $e');
    }
  }

  // ─── Deteksi Port Otomatis ────────────────────────────────────────────────

  /// Jalankan satu siklus deteksi bila belum ada koneksi dan backoff sudah
  /// lewat. Dipanggil oleh read-loop setiap tick (tidak menimbulkan spam
  /// karena hanya scan saat benar-benar waktunya).
  void _maybeStartDetection() {
    if (_detecting || _disposed) return;
    final now = DateTime.now();
    if (_nextDetectAt != null && now.isBefore(_nextDetectAt!)) return;
    unawaited(_detectPort());
  }

  /// Coba port SATU PER SATU sampai menemukan microcontroller (dibuktikan
  /// dengan balasan `PONG_SMART_VENDING` untuk perintah `PING`).
  ///
  /// Diberi dua lapis timeout: [_probeTimeout] per port dan
  /// [_detectTotalTimeout] untuk seluruh siklus. Bila gagal, siklus diulang
  /// setelah [_detectRetryInterval] — jadi colok microcontroller kapan pun
  /// tetap otomatis terhubung tanpa restart aplikasi.
  Future<void> _detectPort() async {
    _detecting = true;
    final started = DateTime.now();
    try {
      final candidates = _candidatePorts();
      debugPrint(
        '[SerialBridge] 🔎 Deteksi port ESP32 otomatis: '
        '${candidates.length} port dicoba '
        '(timeout ${_probeTimeout.inSeconds} dtk/port, '
        'total ${_detectTotalTimeout.inSeconds} dtk)',
      );

      for (final name in candidates) {
        if (_disposed) return;

        final remaining =
            _detectTotalTimeout - DateTime.now().difference(started);
        if (remaining <= Duration.zero) break;
        final timeout = remaining < _probeTimeout ? remaining : _probeTimeout;

        if (await _probePort(name, timeout)) {
          _activePortName = name;
          _nextDetectAt = null;
          debugPrint(
            '[SerialBridge] ✅ ESP32 terhubung otomatis di $name '
            '(${DateTime.now().difference(started).inMilliseconds} ms)',
          );
          return;
        }
      }

      final elapsed = DateTime.now().difference(started);
      if (elapsed >= _detectTotalTimeout) {
        debugPrint(
          '[SerialBridge] ⏱ Deteksi port berhenti: timeout total '
          '${_detectTotalTimeout.inSeconds} dtk. '
          'Ulangi dalam ${_detectRetryInterval.inSeconds} dtk.',
        );
      } else {
        debugPrint(
          '[SerialBridge] ❌ ESP32 tidak ditemukan di port yang tersedia. '
          'Ulangi dalam ${_detectRetryInterval.inSeconds} dtk.',
        );
      }
      _nextDetectAt = DateTime.now().add(_detectRetryInterval);
    } finally {
      _detecting = false;
    }
  }

  /// Daftar port yang akan dicoba, berurutan: port yang sedang dipakai
  /// (reconnect cepat), port konfigurasi manual, lalu semua port tersisa.
  List<String> _candidatePorts() {
    List<String> available;
    try {
      available = List.of(SerialPort.availablePorts);
    } catch (e) {
      debugPrint('[SerialBridge] Gagal membaca daftar port: $e');
      available = [];
    }

    final seen = <String>{};
    final ordered = <String>[];
    for (final name in [_activePortName, portName]) {
      if (name != null &&
          name.isNotEmpty &&
          available.contains(name) &&
          seen.add(name)) {
        ordered.add(name);
      }
    }
    for (final name in available) {
      if (seen.add(name)) ordered.add(name);
    }
    return ordered;
  }

  /// Buka satu port kandidat, kirim `PING` (dan ulangi setelah ESP32 selesai
  /// auto-reset ~1.2 dtk), lalu tunggu balasan identitas firmware maks
  /// [timeout]. Port kandidat ditutup kembali bila bukan ESP32.
  ///
  /// Tanda tangan firmware yang diterima:
  /// - `PONG_SMART_VENDING`  → firmware baru (handshake PING/PONG)
  /// - `SHIFT_OUT`           → banner boot firmware vending (lama maupun baru)
  /// - `ERROR_UNKNOWN_COMMAND` → firmware lama membalas PING yang belum
  ///   dikenalinya dengan error khas firmware ini
  Future<bool> _probePort(String name, Duration timeout) async {
    const signatures = [
      'PONG_SMART_VENDING',
      'SHIFT_OUT',
      'ERROR_UNKNOWN_COMMAND',
    ];

    SerialPort? candidate;
    var adopted = false;
    try {
      candidate = SerialPort(name);
      if (!candidate.openReadWrite()) {
        debugPrint('[SerialBridge]   $name: tidak bisa dibuka');
        return false;
      }
      candidate.config = SerialPortConfig()
        ..baudRate = baudRate
        ..bits = 8
        ..stopBits = 1
        ..parity = SerialPortParity.none;

      final probeStarted = DateTime.now();
      final deadline = probeStarted.add(timeout);

      _drainPort(candidate);
      candidate.write(Uint8List.fromList('PING\n'.codeUnits));

      var retriedAfterBoot = false;
      while (DateTime.now().isBefore(deadline) && !_disposed) {
        await Future.delayed(const Duration(milliseconds: 100));

        // Membuka port bisa me-reset ESP32 (auto-reset). Setelah boot selesai
        // kirim PING kedua — PING pertama sering hilang saat proses reset.
        if (!retriedAfterBoot &&
            DateTime.now().difference(probeStarted) >=
                const Duration(milliseconds: 1200)) {
          retriedAfterBoot = true;
          if (candidate.bytesAvailable > 0) {
            _drainPort(candidate);
            candidate.write(Uint8List.fromList('PING\n'.codeUnits));
          }
        }

        final reply = _readTextFrom(candidate);
        if (reply != null &&
            signatures.any(reply.contains)) {
          _port = candidate; // dipertahankan untuk read-loop biasa
          adopted = true;
          return true;
        }
      }

      debugPrint(
        '[SerialBridge]   $name: bukan ESP32 (timeout '
        '${timeout.inMilliseconds} ms)',
      );
      return false;
    } catch (e) {
      debugPrint('[SerialBridge]   $name: gagal ($e)');
      return false;
    } finally {
      if (!adopted) {
        try {
          candidate?.close();
        } catch (_) {
          // Port mungkin sudah tertutup sendiri.
        }
        candidate?.dispose();
      }
    }
  }

  /// Buang sisa byte di buffer port (boot log ESP32 dsb).
  void _drainPort(SerialPort port) {
    try {
      var guard = 0;
      while (port.bytesAvailable > 0 && guard++ < 32) {
        if (port.read(port.bytesAvailable, timeout: 50).isEmpty) break;
      }
    } catch (_) {
      // Buffer tidak bisa dibaca → biarkan, probe tetap lanjut.
    }
  }

  /// Baca yang tersedia di port sebagai teks, atau null bila kosong.
  String? _readTextFrom(SerialPort port) {
    try {
      final available = port.bytesAvailable;
      if (available <= 0) return null;
      final data = port.read(available, timeout: 100);
      if (data.isEmpty) return null;
      return String.fromCharCodes(data);
    } catch (_) {
      return null;
    }
  }

  // ─── Write Operations ─────────────────────────────────────────────────────

  void _writeLine(String command) {
    final data = '$command\n';

    if (_port != null && _port!.isOpen) {
      final bytes = data.codeUnits;
      _port!.write(Uint8List.fromList(bytes));
    }
  }

  // ─── Read Operations ──────────────────────────────────────────────────────

  String? _readLine() {
    return _readSerialLine();
  }

  String? _readSerialLine() {
    if (_port == null || !_port!.isOpen) return null;
    try {
      final available = _port!.bytesAvailable;
      if (available <= 0) return null;
      final data = _port!.read(available, timeout: 100);
      if (data.isEmpty) return null;
      debugPrint('[SerialBridge] Received: ${String.fromCharCodes(data)}');
      return String.fromCharCodes(data);
    } catch (_) {
      return null;
    }
  }

  // ─── Serial Port Read Loop ────────────────────────────────────────────────

  void _startReadLoop() {
    Timer.periodic(const Duration(milliseconds: 100), (timer) {
      if (_disposed) {
        timer.cancel();
        return;
      }

      // Belum tersambung → jalankan (atau tunggu) deteksi port otomatis.
      // Tidak ada error yang di-spam di sini; deteksi punya backoff sendiri.
      if (_port == null || !_port!.isOpen) {
        _maybeStartDetection();
        return;
      }

      try {
        final line = _readSerialLine();
        if (line == null) return;
        _handleLine(line.trim());
      } catch (e) {
        debugPrint('[SerialBridge] Read error: $e');
        _port?.dispose();
        _port = null;
        // Koneksi terputus (kabel dicabut dll.) → deteksi ulang segera
        // dengan mempertahankan _activePortName sebagai kandidat pertama.
        _nextDetectAt = null;
      }
    });
  }


  // ─── Event Handler ────────────────────────────────

  void _handleLine(String line) {
    final normalized = line.toUpperCase();

    if (normalized == 'EVENT_USER_DETECTED') {
      eventBus.publish(
        const MachineEvent(type: 'USER_DETECTED', data: {}),
      );
    } else if (normalized == 'EVENT_USER_LEFT') {
      eventBus.publish(
        const MachineEvent(type: 'USER_LEFT', data: {}),
      );
    } else if (normalized == 'EVENT_ACCEPT') {
      eventBus.publish(
        const MachineEvent(type: 'KEYPAD_ACCEPT', data: {}),
      );
    } else if (normalized == 'EVENT_CANCEL' ||
        normalized == 'EVENT_DECLINED') {
      eventBus.publish(
        const MachineEvent(type: 'KEYPAD_CANCEL', data: {}),
      );
    } else if (normalized.startsWith('EVENT_KEY_') &&
        normalized.length == 11) {
      final digit = normalized.substring(10);
      // if (RegExp(r'^\d$').hasMatch(digit)) {
      debugPrint('[SerialBridge] Handling digit: ${digit}');
      eventBus.publish(
        MachineEvent(type: 'KEYPAD_DIGIT', data: {'digit': digit}),
      );
      // }
    } else if (normalized.startsWith('WARNING_NO_DROP_')) {
      final slotCode = normalized.substring(16);
      eventBus.publish(MachineEvent(
        type: 'DROP_WARNING',
        data: {'slot': slotCode, 'reason': 'no_ir_detected'},
      ));
    } else if (normalized.startsWith('RESET_OK_')) {
      final slotCode = normalized.substring(9);
      eventBus.publish(MachineEvent(
        type: 'SLOT_RESET',
        data: {'slot': slotCode},
      ));
    } else if (normalized.isNotEmpty) {
      debugPrint('[SerialBridge] Unhandled: $line');
    }
  }
}

class SerialBridgeError implements Exception {
  final String message;
  SerialBridgeError(this.message);

  @override
  String toString() => 'SerialBridgeError: $message';
}
