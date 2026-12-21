import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';

class LocalServerService {
  static const int defaultWsPort = 8765;
  static const int discoveryPort = 8766;

  HttpServer? _httpServer;
  RawDatagramSocket? _udpSocket;
  Timer? _beaconTimer;
  final Set<WebSocket> _connectedClients = {};

  final void Function(String text)? onClipboardReceived;
  final void Function(Map<String, dynamic> msg)? onControlMessageReceived;
  final void Function(Uint8List bytes)? onBinaryChunkReceived;
  final void Function(int clientCount)? onClientsChanged;
  final void Function(String log)? onLog;

  bool _isRunning = false;
  bool get isRunning => _isRunning;

  LocalServerService({
    this.onClipboardReceived,
    this.onControlMessageReceived,
    this.onBinaryChunkReceived,
    this.onClientsChanged,
    this.onLog,
  });

  /// Get local IPv4 address
  static Future<String> getLocalIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && addr.type == InternetAddressType.IPv4) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return '127.0.0.1';
  }

  /// Start HTTP/WebSocket server and UDP discovery beacons
  Future<void> start() async {
    if (_isRunning) return;
    try {
      _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, defaultWsPort);
      _isRunning = true;
      final localIp = await getLocalIp();
      onLog?.call('Server listening on ws://$localIp:$defaultWsPort');

      _httpServer!.listen((HttpRequest request) async {
        if (WebSocketTransformer.isUpgradeRequest(request)) {
          final ws = await WebSocketTransformer.upgrade(request);
          _handleNewClient(ws);
        } else {
          request.response.statusCode = HttpStatus.ok;
          request.response.write('TextCast Server Active');
          await request.response.close();
        }
      });

      await _startUdpDiscovery(localIp);
    } catch (e) {
      onLog?.call('Failed to start server: $e');
    }
  }

  void _handleNewClient(WebSocket ws) {
    _connectedClients.add(ws);
    onClientsChanged?.call(_connectedClients.length);
    onLog?.call('Client connected. Total: ${_connectedClients.length}');

    ws.listen(
      (dynamic data) {
        if (data is List<int>) {
          final bytes = data is Uint8List ? data : Uint8List.fromList(data);
          onBinaryChunkReceived?.call(bytes);
          _relayBinary(ws, bytes);
        } else if (data is String) {
          final trimmed = data.trim();
          if (trimmed.startsWith('{') && (trimmed.contains('"cmd"') || trimmed.contains('"FILE_') || trimmed.contains('"TRANSFER_'))) {
            try {
              final map = jsonDecode(trimmed) as Map<String, dynamic>;
              onControlMessageReceived?.call(map);
              _relayText(ws, trimmed);
              return;
            } catch (_) {}
          }
          onClipboardReceived?.call(trimmed);
          _relayText(ws, trimmed);
        }
      },
      onDone: () {
        _connectedClients.remove(ws);
        onClientsChanged?.call(_connectedClients.length);
        onLog?.call('Client disconnected. Total: ${_connectedClients.length}');
      },
      onError: (err) {
        _connectedClients.remove(ws);
        onClientsChanged?.call(_connectedClients.length);
      },
      cancelOnError: true,
    );
  }

  void _relayText(WebSocket sender, String text) {
    for (final client in _connectedClients) {
      if (client != sender) {
        try {
          client.add(text);
        } catch (_) {}
      }
    }
  }

  void _relayBinary(WebSocket sender, Uint8List bytes) {
    for (final client in _connectedClients) {
      if (client != sender) {
        try {
          client.add(bytes);
        } catch (_) {}
      }
    }
  }

  /// Broadcast text or control command to all connected clients
  void broadcast(dynamic message) {
    for (final client in _connectedClients) {
      try {
        client.add(message);
      } catch (_) {}
    }
  }

  Future<void> _startUdpDiscovery(String localIp) async {
    try {
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );
      _udpSocket?.broadcastEnabled = true;

      _udpSocket?.listen((RawSocketEvent event) {
        if (event == RawSocketEvent.read) {
          final datagram = _udpSocket?.receive();
          if (datagram != null) {
            _handleUdpDatagram(datagram, localIp);
          }
        }
      });

      // Send periodic beacon every 2.5 seconds
      _beaconTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
        _sendBeacon(localIp);
      });
    } catch (e) {
      onLog?.call('UDP Discovery error: $e');
    }
  }

  void _sendBeacon(String localIp) {
    if (_udpSocket == null) return;
    final payload = jsonEncode({
      'service': 'textcast',
      'name': Platform.localHostname,
      'ip': localIp,
      'port': defaultWsPort,
      'version': '1.0',
    });
    final bytes = utf8.encode(payload);
    try {
      _udpSocket?.send(bytes, InternetAddress('255.255.255.255'), discoveryPort);
    } catch (_) {}
  }

  void _handleUdpDatagram(Datagram datagram, String localIp) {
    try {
      final msg = utf8.decode(datagram.data).trim();
      if (msg.contains('TEXTCAST_DISCOVER')) {
        final payload = jsonEncode({
          'service': 'textcast',
          'name': Platform.localHostname,
          'ip': localIp,
          'port': defaultWsPort,
          'version': '1.0',
        });
        _udpSocket?.send(utf8.encode(payload), datagram.address, datagram.port);
      }
    } catch (_) {}
  }

  Future<void> stop() async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    try {
      _udpSocket?.close();
    } catch (_) {}
    _udpSocket = null;

    for (final client in _connectedClients) {
      try {
        client.close();
      } catch (_) {}
    }
    _connectedClients.clear();

    try {
      await _httpServer?.close(force: true);
    } catch (_) {}
    _httpServer = null;
    _isRunning = false;
  }
}
