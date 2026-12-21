import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/status.dart' as ws_status;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'services/transfer_models.dart';
import 'services/file_sender_service.dart';
import 'services/file_receiver_service.dart';
import 'services/local_server_service.dart';
import 'services/single_instance_service.dart';
import 'services/windows_registry_service.dart';
import 'services/android_storage_share_service.dart';

final GlobalKey<TextCastHomePageState> textCastHomeKey = GlobalKey<TextCastHomePageState>();

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    final isPrimary = await SingleInstanceService.init(args, (paths) {
      textCastHomeKey.currentState?.handleExternalFiles(paths);
    });
    if (!isPrimary) return;
  }

  runApp(const TextCastApp());
}

class TextCastApp extends StatelessWidget {
  const TextCastApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TextCast',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF00ADB5),
          brightness: Brightness.light,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF00ADB5),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF12141E),
      ),
      home: TextCastHomePage(key: textCastHomeKey),
    );
  }
}

class DiscoveredServer {
  final String name;
  final String ip;
  final int port;
  DateTime lastSeen;

  DiscoveredServer({
    required this.name,
    required this.ip,
    required this.port,
    required this.lastSeen,
  });

  String get id => '$ip:$port';
}

enum SyncDirection {
  pcToPhone,
  phoneToPc,
}

class ClipboardItem {
  final String text;
  final DateTime timestamp;
  final SyncDirection direction;

  ClipboardItem({
    required this.text,
    required this.timestamp,
    required this.direction,
  });
}

enum ConnectionStatus {
  disconnected,
  connecting,
  connected,
}

class TextCastHomePage extends StatefulWidget {
  const TextCastHomePage({super.key});

  @override
  TextCastHomePageState createState() => TextCastHomePageState();
}

class TextCastHomePageState extends State<TextCastHomePage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const String _prefIpKey = 'pc_server_ip';
  static const int _discoveryPort = 8766;
  static const int _defaultWsPort = 8765;

  final TextEditingController _manualIpController = TextEditingController();
  final TextEditingController _quickSendController = TextEditingController();
  final List<ClipboardItem> _history = [];
  final Map<String, DiscoveredServer> _discoveredServers = {};

  RawDatagramSocket? _discoverySocket;
  RawDatagramSocket? _beaconListenerSocket;
  Timer? _probeTimer;
  Timer? _cleanupTimer;
  Timer? _clipboardPollTimer;
  bool _isScanning = false;

  WebSocketChannel? _channel;
  StreamSubscription? _channelSubscription;
  ConnectionStatus _connectionStatus = ConnectionStatus.disconnected;
  DiscoveredServer? _connectedServer;
  bool _manualDisconnect = false;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;
  int _reconnectAttempts = 0;
  bool _isConnectingAttempt = false;
  bool _showManualEntry = false;
  bool _autoSyncPhoneClipboard = true;

  // Echo suppression tokens to prevent loopback
  String _lastReceivedFromPc = '';
  String _lastSentToPc = '';

  static const MethodChannel _settingsChannel = MethodChannel('com.textcast.mobile_app/settings');
  bool _isAccessibilityEnabled = false;

  late AnimationController _pulseController;

  // File transfer & Desktop integrations
  TransferProgress? _activeTransfer;
  String _activeTransferDirection = 'receive'; // 'send' or 'receive'
  Timer? _transferPopupDismissTimer;
  int _lastNotifUpdateMs = 0;
  StreamSubscription? _senderSub;
  StreamSubscription? _receiverSub;
  StreamSubscription? _shareSub;
  late FileSenderService _fileSenderService;
  late FileReceiverService _fileReceiverService;
  LocalServerService? _localServerService;
  bool _isDragging = false;
  bool _isContextMenuRegistered = false;

  void _sendSocketMessage(dynamic message) {
    if (Platform.isWindows && _localServerService != null && _localServerService!.isRunning) {
      _localServerService!.broadcast(message);
    } else {
      _channel?.sink.add(message);
    }
  }

  void _updateTransferNotification(TransferProgress prog, {required bool isSending}) {
    if (!Platform.isAndroid) return;
    final isDone = prog.state == TransferState.completed ||
        prog.state == TransferState.failed ||
        prog.state == TransferState.cancelled;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!isDone && nowMs - _lastNotifUpdateMs < 250) return;
    _lastNotifUpdateMs = nowMs;

    final pct = (prog.progressPercentage * 100).round().clamp(0, 100);
    String title;
    String body;
    bool ongoing = !isDone;
    bool indeterminate = prog.state == TransferState.negotiating;

    if (prog.state == TransferState.completed) {
      title = isSending ? 'Sent to PC' : 'Received from PC';
      body = prog.currentFileName.isNotEmpty
          ? prog.currentFileName
          : (isSending ? 'Transfer complete' : 'Saved to Downloads/TextCast');
    } else if (prog.state == TransferState.failed) {
      title = 'Transfer Failed';
      body = prog.errorMessage ?? 'Could not complete transfer';
    } else if (prog.state == TransferState.cancelled) {
      title = 'Transfer Cancelled';
      body = 'Transfer was stopped';
    } else {
      title = isSending
          ? 'Sending to PC ($pct%)'
          : 'Receiving from PC ($pct%)';
      final speed = prog.speedMBs > 0 ? ' • ${prog.speedMBs.toStringAsFixed(1)} MB/s' : '';
      body = '${prog.currentFileName}$speed';
    }

    _settingsChannel.invokeMethod('showTransferNotification', {
      'title': title,
      'body': body,
      'progress': pct,
      'max': 100,
      'indeterminate': indeterminate,
      'ongoing': ongoing,
    }).catchError((_) {});
  }

  void _onTransferProgressUpdate(TransferProgress prog, {required bool isSending}) {
    if (!mounted) return;
    _transferPopupDismissTimer?.cancel();
    setState(() {
      _activeTransfer = prog;
      _activeTransferDirection = isSending ? 'send' : 'receive';
    });
    _updateTransferNotification(prog, isSending: isSending);

    final isDone = prog.state == TransferState.completed ||
        prog.state == TransferState.failed ||
        prog.state == TransferState.cancelled;
    if (isDone) {
      _transferPopupDismissTimer = Timer(const Duration(seconds: 5), () {
        if (mounted && _activeTransfer == prog) {
          setState(() => _activeTransfer = null);
        }
      });
    }
  }

  void _initFileTransferServices() {
    _fileSenderService = FileSenderService(
      sendToSocket: _sendSocketMessage,
      getPeerIp: () => _connectedServer?.ip,
    );
    _fileReceiverService = FileReceiverService(
      sendToSocket: _sendSocketMessage,
      getPeerIp: () => _connectedServer?.ip,
    );

    _senderSub = _fileSenderService.progressStream.listen((prog) {
      _onTransferProgressUpdate(prog, isSending: true);
      if (mounted) {
        if (prog.state == TransferState.failed) {
          _showSnackBar(prog.errorMessage ?? 'Transfer failed', isError: true);
        }
      }
    });

    _receiverSub = _fileReceiverService.progressStream.listen((prog) {
      _onTransferProgressUpdate(prog, isSending: false);
      if (mounted) {
        if (prog.state == TransferState.failed) {
          _showSnackBar(prog.errorMessage ?? 'Receive failed', isError: true);
        }
      }
    });
  }

  void _initDesktopServer() async {
    if (!Platform.isWindows) return;

    _localServerService = LocalServerService(
      onClipboardReceived: (text) {
        if (mounted) {
          _handleIncomingTextFromPc(text);
        }
      },
      onControlMessageReceived: (msg) {
        _fileSenderService.handleControlMessage(msg);
        _fileReceiverService.handleControlMessage(msg);
      },
      onBinaryChunkReceived: (bytes) {
        _fileReceiverService.handleBinaryChunk(bytes);
      },
      onClientsChanged: (count) {
        if (mounted) {
          setState(() {
            _connectionStatus = count > 0 ? ConnectionStatus.connected : ConnectionStatus.disconnected;
          });
        }
      },
      onLog: (log) {
        debugPrint('[DesktopServer] $log');
      },
    );

    await _localServerService!.start();
    if (mounted) {
      setState(() {
        _connectionStatus = ConnectionStatus.connected;
        _connectedServer = DiscoveredServer(
          name: 'Windows Desktop Host',
          ip: '127.0.0.1',
          port: 8765,
          lastSeen: DateTime.now(),
        );
      });
    }
  }

  Future<void> _checkContextMenuStatus() async {
    if (!Platform.isWindows) return;
    final reg = await WindowsRegistryService.isContextMenuRegistered();
    if (mounted) {
      setState(() {
        _isContextMenuRegistered = reg;
      });
    }
  }

  Future<void> _toggleContextMenu() async {
    if (!Platform.isWindows) return;
    if (_isContextMenuRegistered) {
      await WindowsRegistryService.unregisterContextMenu();
      _showSnackBar('Removed "Send to Phone" from Explorer menu');
    } else {
      await WindowsRegistryService.registerContextMenu();
      _showSnackBar('Added "Send to Phone" to File Explorer menu!');
    }
    await _checkContextMenuStatus();
  }

  Future<void> handleExternalFiles(List<String> paths) async {
    if (paths.isEmpty) return;

    final isConnected = _connectionStatus == ConnectionStatus.connected ||
        (Platform.isWindows && (_localServerService?.isRunning ?? false));

    if (!isConnected) {
      _showSnackBar('Not connected to peer. Waiting for connection...', isError: true);
      return;
    }

    _showSnackBar('Sending ${paths.length} file/folder(s)...');
    await _fileSenderService.startTransfer(paths);
  }

  Future<void> _pickAndSendFiles() async {
    try {
      final files = await FilePicker.pickFiles();
      if (files.isNotEmpty) {
        final validPaths = files.map((f) => f.path).whereType<String>().toList();
        await handleExternalFiles(validPaths);
      }
    } catch (e) {
      _showSnackBar('Error selecting files: $e', isError: true);
    }
  }

  Future<void> _pickAndSendFolder() async {
    try {
      final folderPath = await FilePicker.getDirectoryPath();
      if (folderPath != null && folderPath.isNotEmpty) {
        await handleExternalFiles([folderPath]);
      }
    } catch (e) {
      _showSnackBar('Error selecting folder: $e', isError: true);
    }
  }

  void _initAndroidShareSheet() {
    if (!Platform.isAndroid) return;
    AndroidStorageShareService.init();
    _checkInitialShare();
    _shareSub = AndroidStorageShareService.onShareReceived.listen((items) {
      if (mounted) {
        _showShareModal(items);
      }
    });
  }

  Future<void> _checkInitialShare() async {
    final items = await AndroidStorageShareService.getInitialSharedFiles();
    if (items.isNotEmpty && mounted) {
      _showShareModal(items);
    }
  }

  void _showShareModal(List<SharedItem> items) {
    if (items.isEmpty) return;

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isConnected = _connectionStatus == ConnectionStatus.connected;
    final totalSize = items.fold<int>(0, (sum, i) => sum + i.size);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: theme.scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: colorScheme.outline.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(Icons.share_rounded, color: colorScheme.primary, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Send to PC via TextCast',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                      ),
                      Text(
                        '${items.length} item(s) • ${_formatBytes(totalSize)}',
                        style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: items.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, idx) {
                  final it = items[idx];
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: Icon(
                      it.type == 'text' ? Icons.text_snippet_rounded : Icons.insert_drive_file_rounded,
                      color: colorScheme.primary,
                    ),
                    title: Text(
                      it.name ?? it.text ?? 'Shared item',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: it.size > 0 ? Text(_formatBytes(it.size)) : null,
                  );
                },
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(
                  isConnected ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                  size: 16,
                  color: isConnected ? Colors.greenAccent : Colors.amberAccent,
                ),
                const SizedBox(width: 6),
                Text(
                  isConnected
                      ? 'Target: ${_connectedServer?.name ?? "PC"} (${_connectedServer?.ip})'
                      : 'Not connected to PC. Please connect first.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: isConnected ? Colors.greenAccent : Colors.amberAccent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('Cancel'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    onPressed: isConnected
                        ? () {
                            Navigator.pop(ctx);
                            _streamSharedItems(items);
                          }
                        : null,
                    icon: const Icon(Icons.bolt_rounded, size: 20),
                    label: const Text('Stream to PC', style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _streamSharedItems(List<SharedItem> items) async {
    final textItems = items.where((i) => i.type == 'text' && (i.text?.isNotEmpty ?? false)).toList();
    final fileItems = items.where((i) => i.type == 'file' && i.uri != null).toList();

    for (final t in textItems) {
      await _sendTextToPc(t.text!);
    }

    if (fileItems.isNotEmpty) {
      final transferItems = fileItems.map((fi) => PreparedTransferItem(
        relativePath: fi.name ?? 'shared_${DateTime.now().millisecondsSinceEpoch}',
        size: fi.size,
        openRead: () => AndroidStorageShareService.openUriStream(fi.uri!),
        sourceUri: fi.uri,
      )).toList();

      await _fileSenderService.startTransferWithItems(transferItems);
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    )..repeat(reverse: true);

    _initFileTransferServices();
    if (Platform.isWindows) {
      _initDesktopServer();
      _checkContextMenuStatus();
    }
    if (Platform.isAndroid) {
      _initAndroidShareSheet();
    }

    _loadSavedIp();
    _checkAccessibilityStatus();
    _startWifiScan();
    _startClipboardWatcher();
  }

  Future<void> _checkAccessibilityStatus() async {
    try {
      final bool? enabled = await _settingsChannel.invokeMethod<bool>('isAccessibilityEnabled');
      if (mounted && enabled != null) {
        setState(() {
          _isAccessibilityEnabled = enabled;
        });
      }
    } catch (_) {}
  }

  Future<void> _openAccessibilitySettings() async {
    try {
      await _settingsChannel.invokeMethod('openAccessibilitySettings');
    } catch (e) {
      _showSnackBar('Cannot open Accessibility settings: $e', isError: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pulseController.dispose();
    _stopWifiScan(updateState: false);
    _clipboardPollTimer?.cancel();
    _reconnectTimer?.cancel();
    _heartbeatTimer?.cancel();
    _transferPopupDismissTimer?.cancel();
    _stopKeepAliveService();
    _cleanupChannel();
    _senderSub?.cancel();
    _receiverSub?.cancel();
    _shareSub?.cancel();
    _fileSenderService.dispose();
    _fileReceiverService.dispose();
    _localServerService?.stop();
    SingleInstanceService.dispose();
    _manualIpController.dispose();
    _quickSendController.dispose();
    super.dispose();
  }

  bool _isAppResumed = true;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isAppResumed = state == AppLifecycleState.resumed;
    if (_isAppResumed) {
      _checkAccessibilityStatus();
      // Immediately recover connection if it dropped while in background
      if (!_manualDisconnect &&
          _connectedServer != null &&
          _connectionStatus != ConnectionStatus.connected &&
          !_isConnectingAttempt) {
        _reconnectAttempts = 0;
        _connect(_connectedServer!.ip, _connectedServer!.port,
            serverName: _connectedServer!.name, isAutoReconnect: true);
      }
      if (_autoSyncPhoneClipboard) {
        Future.delayed(const Duration(milliseconds: 200), () {
          if (mounted && _isAppResumed && _connectionStatus == ConnectionStatus.connected) {
            _checkPhoneClipboard();
          }
        });
      }
    }
  }

  Future<void> _loadSavedIp() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedIp = prefs.getString(_prefIpKey) ?? '';
      if (savedIp.isNotEmpty) {
        setState(() {
          _manualIpController.text = savedIp;
        });
      }
    } catch (e) {
      debugPrint('Error loading saved IP: $e');
    }
  }

  Future<void> _saveIp(String ip) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefIpKey, ip.trim());
    } catch (e) {
      debugPrint('Error saving IP: $e');
    }
  }

  // ===================== BIDIRECTIONAL CLIPBOARD ENGINE =====================

  void _startClipboardWatcher() {
    _clipboardPollTimer?.cancel();
    // Polls clipboard every 750ms ONLY while app is in foreground (prevents background ClipboardService spam)
    _clipboardPollTimer = Timer.periodic(const Duration(milliseconds: 750), (_) {
      if (_isAppResumed && _autoSyncPhoneClipboard && _connectionStatus == ConnectionStatus.connected) {
        _checkPhoneClipboard();
      }
    });
  }

  Future<void> _checkPhoneClipboard() async {
    if (_connectionStatus != ConnectionStatus.connected) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) return;

      // Echo suppression: only sync if different from last received from PC and last sent to PC
      if (text != _lastReceivedFromPc && text != _lastSentToPc) {
        _sendTextToPc(text, fromAutoDetect: true);
      }
    } catch (_) {}
  }

  Future<void> _sendTextToPc(String text, {bool fromAutoDetect = false}) async {
    if (_connectionStatus != ConnectionStatus.connected || _channel == null) {
      _showSnackBar('Not connected to PC', isError: true);
      return;
    }

    final trimmed = text.trim();
    if (trimmed.isEmpty) return;

    _lastSentToPc = trimmed;

    try {
      _channel?.sink.add(trimmed);

      setState(() {
        _history.insert(
          0,
          ClipboardItem(
            text: trimmed,
            timestamp: DateTime.now(),
            direction: SyncDirection.phoneToPc,
          ),
        );
      });

      final preview = trimmed.length > 35 ? '${trimmed.substring(0, 32)}...' : trimmed;
      _showSnackBar(fromAutoDetect ? 'Phone copy synced to PC: "$preview"' : 'Sent to PC clipboard: "$preview"');
    } catch (e) {
      _showSnackBar('Failed to send text to PC: $e', isError: true);
    }
  }

  Future<void> _sendCurrentPhoneClipboardManual() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) {
        _showSnackBar('Phone clipboard is currently empty', isError: true);
        return;
      }
      await _sendTextToPc(text, fromAutoDetect: false);
    } catch (e) {
      _showSnackBar('Error reading clipboard: $e', isError: true);
    }
  }

  // ===================== WI-FI DISCOVERY ENGINE =====================

  void _startWifiScan() async {
    _stopWifiScan();
    if (!mounted) return;

    setState(() {
      _isScanning = true;
    });

    try {
      // 1. Bind discovery socket for active probe broadcasts and unicast replies
      _discoverySocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _discoverySocket?.broadcastEnabled = true;

      _discoverySocket?.listen((RawSocketEvent event) {
        if (event == RawSocketEvent.read) {
          final datagram = _discoverySocket?.receive();
          if (datagram != null) {
            _handleDiscoveryPacket(datagram);
          }
        }
      });

      // 2. Also try binding beacon listener on 8766 to catch periodic server broadcasts
      try {
        _beaconListenerSocket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          _discoveryPort,
          reuseAddress: true,
          reusePort: !Platform.isWindows,
        );
        _beaconListenerSocket?.broadcastEnabled = true;
        _beaconListenerSocket?.listen((RawSocketEvent event) {
          if (event == RawSocketEvent.read) {
            final datagram = _beaconListenerSocket?.receive();
            if (datagram != null) {
              _handleDiscoveryPacket(datagram);
            }
          }
        });
      } catch (e) {
        debugPrint('Beacon listener bind note: $e');
      }

      // 3. Send initial probe immediately
      _sendDiscoveryProbe();

      // 4. Send probe every 1.8 seconds while scanning
      _probeTimer = Timer.periodic(const Duration(milliseconds: 1800), (_) {
        _sendDiscoveryProbe();
      });

      // 5. Periodic cleanup of stale servers (inactive for > 10 seconds)
      _cleanupTimer = Timer.periodic(const Duration(seconds: 4), (_) {
        final now = DateTime.now();
        final staleIds = <String>[];
        _discoveredServers.forEach((key, server) {
          if (now.difference(server.lastSeen).inSeconds > 10) {
            staleIds.add(key);
          }
        });
        if (staleIds.isNotEmpty && mounted) {
          setState(() {
            for (final id in staleIds) {
              _discoveredServers.remove(id);
            }
          });
        }
      });
    } catch (e) {
      debugPrint('Error initiating Wi-Fi scan: $e');
      if (mounted) {
        setState(() {
          _isScanning = false;
        });
      }
    }
  }

  Future<void> _sendDiscoveryProbe() async {
    if (_discoverySocket == null) return;
    const probeMessage = '{"cmd":"TEXTCAST_DISCOVER"}';
    final bytes = utf8.encode(probeMessage);

    try {
      // Broadcast to universal broadcast address
      _discoverySocket?.send(
        bytes,
        InternetAddress('255.255.255.255'),
        _discoveryPort,
      );

      // Also broadcast to each local interface subnet broadcast (e.g. 192.168.1.255)
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );

      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length == 4) {
            final subnetBroadcast = '${parts[0]}.${parts[1]}.${parts[2]}.255';
            try {
              _discoverySocket?.send(
                bytes,
                InternetAddress(subnetBroadcast),
                _discoveryPort,
              );
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      debugPrint('Error sending discovery probe: $e');
    }
  }

  void _handleDiscoveryPacket(Datagram datagram) {
    try {
      final raw = utf8.decode(datagram.data).trim();
      final data = jsonDecode(raw) as Map<String, dynamic>;

      if (data['service'] == 'textcast') {
        final name = data['name']?.toString() ?? 'PC Server';
        var ip = data['ip']?.toString() ?? '';
        if (ip.isEmpty || ip == '0.0.0.0' || ip == '127.0.0.1') {
          ip = datagram.address.address;
        }
        final port = (data['port'] as num?)?.toInt() ?? _defaultWsPort;

        final server = DiscoveredServer(
          name: name,
          ip: ip,
          port: port,
          lastSeen: DateTime.now(),
        );

        if (mounted) {
          setState(() {
            _discoveredServers[server.id] = server;
          });
        }
      }
    } catch (e) {
      // Ignore non-json or unrelated datagrams
    }
  }

  void _stopWifiScan({bool updateState = true}) {
    _probeTimer?.cancel();
    _probeTimer = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    try {
      _discoverySocket?.close();
    } catch (_) {}
    _discoverySocket = null;
    try {
      _beaconListenerSocket?.close();
    } catch (_) {}
    _beaconListenerSocket = null;
    if (updateState && mounted) {
      setState(() {
        _isScanning = false;
      });
    } else {
      _isScanning = false;
    }
  }

  // ===================== WEBSOCKET CONNECTION =====================

  Future<void> _startKeepAliveService(String serverLabel) async {
    if (!Platform.isAndroid) return;
    try {
      await _settingsChannel.invokeMethod('startKeepAliveService', {'label': serverLabel});
    } catch (_) {}
  }

  Future<void> _stopKeepAliveService() async {
    if (!Platform.isAndroid) return;
    try {
      await _settingsChannel.invokeMethod('stopKeepAliveService');
    } catch (_) {}
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_connectionStatus == ConnectionStatus.connected && _channel != null) {
        try {
          _channel?.sink.add('__TEXTCAST_PING__');
        } catch (e) {
          debugPrint('Heartbeat send failed: $e');
          _handleDisconnection('Connection lost');
        }
      }
    });
  }

  void _cleanupChannel() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _channelSubscription?.cancel();
    _channelSubscription = null;
    try {
      _channel?.sink.close(ws_status.goingAway);
    } catch (_) {}
    _channel = null;
  }

  void _connectToServer(DiscoveredServer server) {
    _reconnectAttempts = 0;
    _connect(server.ip, server.port, serverName: server.name);
  }

  void _connectManual() {
    final input = _manualIpController.text.trim();
    if (input.isEmpty) {
      _showSnackBar('Please enter your PC IPv4 address', isError: true);
      return;
    }
    var cleanIp = input.replaceAll('http://', '').replaceAll('ws://', '').replaceAll('/', '');
    int port = _defaultWsPort;
    if (cleanIp.contains(':')) {
      final parts = cleanIp.split(':');
      cleanIp = parts[0];
      port = int.tryParse(parts[1]) ?? _defaultWsPort;
    }
    _connect(cleanIp, port, serverName: 'PC Server');
  }

  void _connect(String ip, int port, {String serverName = 'PC Server', bool isAutoReconnect = false}) async {
    if (_isConnectingAttempt) return;
    _isConnectingAttempt = true;

    await _saveIp(ip);
    _manualDisconnect = false;
    _reconnectTimer?.cancel();

    if (mounted) {
      setState(() {
        _connectionStatus = ConnectionStatus.connecting;
        _connectedServer = DiscoveredServer(
          name: serverName,
          ip: ip,
          port: port,
          lastSeen: DateTime.now(),
        );
      });
    }

    _cleanupChannel();
    final wsUri = Uri.parse('ws://$ip:$port');

    try {
      final channel = WebSocketChannel.connect(wsUri);
      _channel = channel;

      // Wait until the WebSocket handshake actually completes before marking connected
      await channel.ready.timeout(const Duration(seconds: 6));

      if (_manualDisconnect || _channel != channel) {
        try {
          channel.sink.close(ws_status.goingAway);
        } catch (_) {}
        _isConnectingAttempt = false;
        return;
      }

      _channelSubscription = channel.stream.listen(
        (dynamic data) {
          if (_connectionStatus != ConnectionStatus.connected && mounted) {
            setState(() {
              _connectionStatus = ConnectionStatus.connected;
            });
          }

          if (data is List<int>) {
            final bytes = data is Uint8List ? data : Uint8List.fromList(data);
            _fileReceiverService.handleBinaryChunk(bytes);
          } else if (data is String) {
            final trimmed = data.trim();
            if (trimmed == '__TEXTCAST_PONG__' || trimmed == '__TEXTCAST_PING__') {
              return;
            }
            if (trimmed.startsWith('{') && (trimmed.contains('"cmd"') || trimmed.contains('"FILE_') || trimmed.contains('"TRANSFER_'))) {
              try {
                final map = jsonDecode(trimmed) as Map<String, dynamic>;
                final cmd = map['cmd']?.toString() ?? '';
                if (cmd.startsWith('FILE_') || cmd.startsWith('TRANSFER_')) {
                  _fileSenderService.handleControlMessage(map);
                  _fileReceiverService.handleControlMessage(map);
                  return;
                }
              } catch (_) {}
            }
            _handleIncomingTextFromPc(trimmed);
          }
        },
        onError: (error) {
          debugPrint('WebSocket error: $error');
          _handleDisconnection('Connection error: $error');
        },
        onDone: () {
          debugPrint('WebSocket closed');
          _handleDisconnection('Disconnected from server');
        },
        cancelOnError: true,
      );

      _isConnectingAttempt = false;
      _reconnectAttempts = 0;

      if (mounted) {
        setState(() {
          _connectionStatus = ConnectionStatus.connected;
        });
        if (!isAutoReconnect) {
          _showSnackBar('Connected to $serverName ($ip)');
        }
      }

      _startHeartbeat();
      _startKeepAliveService('$serverName ($ip)');

      // Immediately check and auto-sync phone clipboard on connection
      Future.delayed(const Duration(milliseconds: 300), () {
        if (mounted && _isAppResumed && _connectionStatus == ConnectionStatus.connected) {
          _checkPhoneClipboard();
        }
      });
    } catch (e) {
      _isConnectingAttempt = false;
      _handleDisconnection('Failed to connect: $e', silent: isAutoReconnect);
    }
  }

  void _disconnect() {
    _manualDisconnect = true;
    _isConnectingAttempt = false;
    _reconnectAttempts = 0;
    _reconnectTimer?.cancel();
    _stopKeepAliveService();
    _cleanupChannel();
    setState(() {
      _connectionStatus = ConnectionStatus.disconnected;
      _connectedServer = null;
    });
    _showSnackBar('Disconnected from PC server');
    _startWifiScan();
  }

  void _handleDisconnection(String reason, {bool silent = false}) {
    _isConnectingAttempt = false;
    if (_connectionStatus == ConnectionStatus.disconnected && _manualDisconnect) {
      return;
    }

    _cleanupChannel();

    if (mounted) {
      setState(() {
        _connectionStatus = ConnectionStatus.disconnected;
      });
      // Only show error toast on first drop, not during repeated quiet retries
      if (!silent && _reconnectAttempts == 0) {
        _showSnackBar('Connection lost — reconnecting...', isError: true);
      }
    }

    // Persistent auto-reconnect until user manually taps Disconnect
    if (!_manualDisconnect && _connectedServer != null) {
      _reconnectTimer?.cancel();
      _reconnectAttempts++;
      final delaySec = _reconnectAttempts <= 1 ? 2 : (_reconnectAttempts <= 3 ? 3 : 5);
      _reconnectTimer = Timer(Duration(seconds: delaySec), () {
        if (!_manualDisconnect &&
            mounted &&
            _connectionStatus != ConnectionStatus.connected &&
            _connectedServer != null) {
          _connect(
            _connectedServer!.ip,
            _connectedServer!.port,
            serverName: _connectedServer!.name,
            isAutoReconnect: true,
          );
        }
      });
    }
  }

  Future<void> _handleIncomingTextFromPc(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;

    // Echo suppression tracking: remember this came from PC
    _lastReceivedFromPc = trimmed;
    _lastSentToPc = trimmed;

    // 1. Copy directly to Android system clipboard
    await Clipboard.setData(ClipboardData(text: trimmed));

    // 2. Prepend to history
    setState(() {
      _history.insert(
        0,
        ClipboardItem(
          text: trimmed,
          timestamp: DateTime.now(),
          direction: SyncDirection.pcToPhone,
        ),
      );
    });

    // 3. Show confirmation SnackBar
    final preview = trimmed.length > 35 ? '${trimmed.substring(0, 32)}...' : trimmed;
    _showSnackBar('PC copy synced to phone: "$preview"');
  }

  Future<void> _copyItem(ClipboardItem item) async {
    await Clipboard.setData(ClipboardData(text: item.text));
    HapticFeedback.lightImpact();
    final preview = item.text.length > 35 ? '${item.text.substring(0, 32)}...' : item.text;
    _showSnackBar('Copied to clipboard: "$preview"');
  }

  void _clearHistory() {
    if (_history.isEmpty) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear History'),
        content: const Text('Are you sure you want to remove all saved clipboard entries?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              setState(() {
                _history.clear();
              });
              _showSnackBar('Clipboard history cleared');
            },
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }

  void _showSnackBar(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError
            ? Theme.of(context).colorScheme.error
            : Theme.of(context).colorScheme.primaryContainer,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  String _formatTime(DateTime dt) {
    final hour = dt.hour.toString().padLeft(2, '0');
    final minute = dt.minute.toString().padLeft(2, '0');
    final second = dt.second.toString().padLeft(2, '0');
    return '$hour:$minute:$second';
  }

  // ===================== UI BUILD =====================

  Widget _buildFloatingTransferPopup(ThemeData theme, ColorScheme colorScheme) {
    final transfer = _activeTransfer;
    if (transfer == null || transfer.state == TransferState.idle) {
      return const SizedBox.shrink();
    }

    final isSending = _activeTransferDirection == 'send';
    final isComplete = transfer.state == TransferState.completed;
    final isFailed = transfer.state == TransferState.failed;
    final isCancelled = transfer.state == TransferState.cancelled;
    final isDone = isComplete || isFailed || isCancelled;
    final pct = (transfer.progressPercentage * 100).clamp(0.0, 100.0);

    final Color accentColor = isComplete
        ? Colors.greenAccent
        : (isFailed || isCancelled
            ? Colors.redAccent
            : (isSending ? colorScheme.primary : Colors.greenAccent));

    String etaString = '';
    if (!isDone && transfer.speedMBs > 0 && transfer.totalBytes > transfer.bytesTransferred) {
      final remainingBytes = transfer.totalBytes - transfer.bytesTransferred;
      final remainingSec = (remainingBytes / (1024 * 1024)) / transfer.speedMBs;
      if (remainingSec < 60) {
        etaString = ' • ${remainingSec.toInt()}s left';
      } else {
        etaString = ' • ${(remainingSec / 60).toInt()}m ${(remainingSec % 60).toInt()}s left';
      }
    }

    final String headerLabel = isComplete
        ? (isSending ? 'Sent to PC' : 'Received from PC')
        : (isFailed
            ? 'Transfer Failed'
            : (isCancelled
                ? 'Transfer Cancelled'
                : (isSending
                    ? 'Sending to PC (${transfer.currentFileIndex}/${transfer.totalFiles})'
                    : 'Receiving from PC (${transfer.currentFileIndex}/${transfer.totalFiles})')));

    return Material(
      elevation: 14,
      color: const Color(0xFF1E2030),
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: accentColor.withValues(alpha: 0.65), width: 1.4),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(7),
                  decoration: BoxDecoration(
                    color: accentColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    isComplete
                        ? Icons.check_circle_rounded
                        : (isFailed || isCancelled
                            ? Icons.error_outline_rounded
                            : (isSending ? Icons.upload_rounded : Icons.download_rounded)),
                    color: accentColor,
                    size: 18,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    headerLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: accentColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                ),
                if (isDone)
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () {
                      _transferPopupDismissTimer?.cancel();
                      setState(() => _activeTransfer = null);
                    },
                  )
                else
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.redAccent,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    ),
                    onPressed: () {
                      _fileSenderService.cancel();
                      _fileReceiverService.cancel();
                    },
                    child: const Text('Cancel', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              isFailed
                  ? (transfer.errorMessage ?? 'Transfer failed')
                  : (transfer.currentFileName.isNotEmpty
                      ? transfer.currentFileName.split('/').last
                      : 'Preparing transfer...'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                value: transfer.state == TransferState.negotiating ? null : (isComplete ? 1.0 : transfer.progressPercentage),
                minHeight: 7,
                backgroundColor: Colors.white.withValues(alpha: 0.12),
                valueColor: AlwaysStoppedAnimation<Color>(accentColor),
              ),
            ),
            const SizedBox(height: 7),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text(
                    '${_formatBytes(transfer.bytesTransferred)} / ${_formatBytes(transfer.totalBytes)}'
                    '${transfer.speedMBs > 0 ? " • ${transfer.speedMBs.toStringAsFixed(1)} MB/s" : ""}'
                    '$etaString',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Colors.white.withValues(alpha: 0.72), fontSize: 11),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  isComplete ? '100%' : '${pct.toStringAsFixed(0)}%',
                  style: TextStyle(color: accentColor, fontWeight: FontWeight.bold, fontSize: 11),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTransferProgressCard(ThemeData theme, ColorScheme colorScheme) {
    final transfer = _activeTransfer;
    if (transfer == null || transfer.state == TransferState.idle) {
      return const SizedBox.shrink();
    }

    final isDone = transfer.state == TransferState.completed ||
        transfer.state == TransferState.failed ||
        transfer.state == TransferState.cancelled;

    String etaString = '';
    if (!isDone && transfer.speedMBs > 0 && transfer.totalBytes > transfer.bytesTransferred) {
      final remainingBytes = transfer.totalBytes - transfer.bytesTransferred;
      final remainingSec = (remainingBytes / (1024 * 1024)) / transfer.speedMBs;
      if (remainingSec < 60) {
        etaString = '${remainingSec.toInt()}s left';
      } else {
        etaString = '${(remainingSec / 60).toInt()}m ${(remainingSec % 60).toInt()}s left';
      }
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: transfer.state == TransferState.completed
              ? Colors.greenAccent.withValues(alpha: 0.5)
              : (transfer.state == TransferState.failed
                  ? Colors.redAccent.withValues(alpha: 0.5)
                  : colorScheme.primary.withValues(alpha: 0.4)),
          width: 1.5,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(
                    transfer.state == TransferState.completed
                        ? Icons.check_circle_rounded
                        : (transfer.state == TransferState.failed
                            ? Icons.error_rounded
                            : (transfer.state == TransferState.cancelled
                                ? Icons.cancel_outlined
                                : Icons.sync_rounded)),
                    color: transfer.state == TransferState.completed
                        ? Colors.greenAccent
                        : (transfer.state == TransferState.failed
                            ? Colors.redAccent
                            : (transfer.state == TransferState.cancelled
                                ? Colors.amberAccent
                                : colorScheme.primary)),
                    size: 22,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    transfer.state == TransferState.completed
                        ? 'Transfer Complete'
                        : (transfer.state == TransferState.failed
                            ? 'Transfer Failed'
                            : (transfer.state == TransferState.cancelled
                                ? 'Transfer Cancelled'
                                : 'Transferring ${transfer.currentFileIndex}/${transfer.totalFiles}')),
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (transfer.state == TransferState.completed && Platform.isWindows)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      icon: const Icon(Icons.folder_open_rounded, size: 16),
                      label: const Text('Open Folder', style: TextStyle(fontSize: 11)),
                      onPressed: () {
                        final userProfile = Platform.environment['USERPROFILE'] ?? 'C:\\Users\\Public';
                        final dl = '$userProfile\\Downloads\\TextCast';
                        Process.run('explorer.exe', [dl]);
                      },
                    ),
                  if (!isDone)
                    IconButton(
                      icon: const Icon(Icons.cancel_rounded, size: 20),
                      tooltip: 'Cancel Transfer',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () {
                        _fileSenderService.cancel();
                        _fileReceiverService.cancel();
                      },
                    )
                  else
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 18),
                      tooltip: 'Dismiss',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () {
                        setState(() => _activeTransfer = null);
                      },
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          LinearProgressIndicator(
            value: isDone ? 1.0 : transfer.progressPercentage,
            backgroundColor: colorScheme.surfaceContainerHighest,
            valueColor: AlwaysStoppedAnimation<Color>(
              transfer.state == TransferState.completed
                  ? Colors.greenAccent
                  : (transfer.state == TransferState.failed ? Colors.redAccent : colorScheme.primary),
            ),
            borderRadius: BorderRadius.circular(4),
            minHeight: 6,
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  transfer.currentFileName,
                  style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${_formatBytes(transfer.bytesTransferred)} / ${_formatBytes(transfer.totalBytes)}'
                ' • ${(transfer.progressPercentage * 100).toStringAsFixed(1)}%'
                '${transfer.speedMBs > 0 ? " • ${transfer.speedMBs.toStringAsFixed(1)} MB/s" : ""}'
                '${etaString.isNotEmpty ? " • $etaString" : ""}',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: colorScheme.primary,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDropOverlay(ThemeData theme, ColorScheme colorScheme) {
    return Positioned.fill(
      child: Container(
        color: Colors.black.withValues(alpha: 0.75),
        child: Center(
          child: Container(
            margin: const EdgeInsets.all(32),
            padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 48),
            decoration: BoxDecoration(
              color: colorScheme.surface.withValues(alpha: 0.95),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: colorScheme.primary,
                width: 3,
              ),
              boxShadow: [
                BoxShadow(
                  color: colorScheme.primary.withValues(alpha: 0.4),
                  blurRadius: 30,
                  spreadRadius: 4,
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.cloud_upload_rounded,
                  size: 72,
                  color: colorScheme.primary,
                ),
                const SizedBox(height: 18),
                Text(
                  'Drop Files or Folders Here',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Transfer raw, zero-compression files directly to phone',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isConnected = _connectionStatus == ConnectionStatus.connected;
    final isConnecting = _connectionStatus == ConnectionStatus.connecting;

    final scaffold = Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(
                Icons.sync_alt_rounded,
                color: colorScheme.onPrimaryContainer,
                size: 20,
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              'TextCast 2-Way',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ],
        ),
        actions: [
          if (Platform.isWindows)
            IconButton(
              icon: Icon(_isContextMenuRegistered
                  ? Icons.playlist_add_check_rounded
                  : Icons.playlist_add_rounded),
              tooltip: _isContextMenuRegistered
                  ? 'Explorer "Send to Phone" Menu is Active (Click to remove)'
                  : 'Add "Send to Phone" to Windows Explorer Menu',
              onPressed: _toggleContextMenu,
            ),
          if (!isConnected)
            IconButton(
              icon: Icon(_isScanning ? Icons.sync_rounded : Icons.radar_rounded),
              tooltip: _isScanning ? 'Scanning Wi-Fi...' : 'Scan for PC',
              onPressed: _startWifiScan,
            ),
          if (_history.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.delete_sweep_outlined),
              tooltip: 'Clear History',
              onPressed: _clearHistory,
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Top Section: Either Active 2-Way Connection Card OR Wi-Fi PC Discovery Section
            if (isConnected)
              _buildConnectedCard(theme, colorScheme)
            else
              _buildDiscoverySection(theme, colorScheme, isConnecting),

            // History Header
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Clipboard History (${_history.length})',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (isConnected)
                    Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.greenAccent,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '2-Way Sync Active',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: Colors.greenAccent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),

            // History List or Empty View
            Expanded(
              child: _history.isEmpty
                  ? _buildEmptyState(theme, colorScheme, isConnected)
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                      itemCount: _history.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final item = _history[index];
                        return _buildHistoryCard(context, item, index);
                      },
                    ),
            ),
          ],
        ),
      ),
    );

    return DropTarget(
      onDragEntered: (detail) {
        setState(() => _isDragging = true);
      },
      onDragExited: (detail) {
        setState(() => _isDragging = false);
      },
      onDragDone: (detail) {
        setState(() => _isDragging = false);
        final paths = detail.files.map((f) => f.path).toList();
        handleExternalFiles(paths);
      },
      child: Stack(
        children: [
          scaffold,
          if (_activeTransfer != null && _activeTransfer!.state != TransferState.idle)
            Positioned(
              left: 14,
              right: 14,
              bottom: 18,
              child: SafeArea(
                top: false,
                child: _buildFloatingTransferPopup(theme, colorScheme),
              ),
            ),
          if (_isDragging) _buildDropOverlay(theme, colorScheme),
        ],
      ),
    );
  }

  Widget _buildConnectedCard(ThemeData theme, ColorScheme colorScheme) {
    final serverName = _connectedServer?.name ?? 'PC Server';
    final serverIp = _connectedServer?.ip ?? '';
    final serverPort = _connectedServer?.port ?? _defaultWsPort;

    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: Colors.green.withValues(alpha: 0.3)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(
                    Icons.devices_rounded,
                    color: Colors.green,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        serverName,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '$serverIp:$serverPort',
                          maxLines: 1,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'PC ↔ PHONE',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      color: Colors.green,
                    ),
                  ),
                ),
                const Spacer(),
                OutlinedButton.icon(
                  onPressed: _disconnect,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colorScheme.error,
                    side: BorderSide(color: colorScheme.error.withValues(alpha: 0.5)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: const Icon(Icons.link_off_rounded, size: 16),
                  label: const Text('Disconnect', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const Divider(height: 20),

            // System-Wide Background Copy Setup / Status Card
            Container(
              margin: const EdgeInsets.symmetric(vertical: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _isAccessibilityEnabled
                    ? Colors.green.withValues(alpha: 0.12)
                    : colorScheme.primaryContainer.withValues(alpha: 0.25),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _isAccessibilityEnabled
                      ? Colors.green.withValues(alpha: 0.3)
                      : colorScheme.primary.withValues(alpha: 0.3),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    _isAccessibilityEnabled ? Icons.check_circle_rounded : Icons.flash_on_rounded,
                    color: _isAccessibilityEnabled ? Colors.green : colorScheme.primary,
                    size: 26,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _isAccessibilityEnabled
                              ? 'System-Wide Auto-Copy Active'
                              : 'Auto-Copy from Any App',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            color: _isAccessibilityEnabled ? Colors.green : colorScheme.primary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _isAccessibilityEnabled
                              ? 'Text copied anywhere on your phone (Chrome, WhatsApp, etc.) is automatically beamed to your PC clipboard!'
                              : 'Enable TextCast in Accessibility to automatically copy from all apps without opening TextCast.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontSize: 11,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!_isAccessibilityEnabled)
                    FilledButton.tonal(
                      onPressed: _openAccessibilitySettings,
                      style: FilledButton.styleFrom(
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      ),
                      child: const Text('Enable', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                    ),
                ],
              ),
            ),
            Row(
              children: [
                Icon(
                  Icons.autorenew_rounded,
                  size: 18,
                  color: _autoSyncPhoneClipboard ? Colors.greenAccent : colorScheme.outline,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Auto-Sync Phone Copy to PC',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: _autoSyncPhoneClipboard ? colorScheme.onSurface : colorScheme.outline,
                    ),
                  ),
                ),
                Switch(
                  value: _autoSyncPhoneClipboard,
                  onChanged: (val) {
                    setState(() {
                      _autoSyncPhoneClipboard = val;
                    });
                    _showSnackBar(val
                        ? 'Auto-sync from phone to PC enabled'
                        : 'Auto-sync from phone to PC paused');
                  },
                ),
              ],
            ),
            const SizedBox(height: 6),

            // Two-Way Quick Action Row: Send Phone Clipboard to PC!
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _sendCurrentPhoneClipboardManual,
                    style: FilledButton.styleFrom(
                      backgroundColor: colorScheme.primary,
                      foregroundColor: colorScheme.onPrimary,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                    ),
                    icon: const Icon(Icons.upload_rounded, size: 18),
                    label: const Text(
                      'Send Phone Clipboard to PC',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // High-Speed File & Folder Transfer Row
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _pickAndSendFiles,
                    style: OutlinedButton.styleFrom(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    icon: const Icon(Icons.upload_file_rounded, size: 18),
                    label: const Text('Send Files', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _pickAndSendFolder,
                    style: OutlinedButton.styleFrom(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    icon: const Icon(Icons.drive_folder_upload_rounded, size: 18),
                    label: const Text('Send Folder', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                  ),
                ),
              ],
            ),
            if (Platform.isWindows) ...[
              const SizedBox(height: 6),
              InkWell(
                onTap: _toggleContextMenu,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        _isContextMenuRegistered ? Icons.check_circle_rounded : Icons.add_circle_outline_rounded,
                        size: 14,
                        color: _isContextMenuRegistered ? Colors.greenAccent : colorScheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _isContextMenuRegistered
                            ? 'Windows Explorer "Send to Phone" Active'
                            : 'Enable Explorer Right-Click "Send to Phone"',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: _isContextMenuRegistered ? Colors.greenAccent : colorScheme.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),

            // Quick Send custom input
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _quickSendController,
                    decoration: InputDecoration(
                      hintText: 'Type text to send to PC...',
                      hintStyle: TextStyle(fontSize: 12, color: colorScheme.outline),
                      isDense: true,
                      filled: true,
                      fillColor: theme.cardColor.withValues(alpha: 0.6),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    onSubmitted: (val) {
                      if (val.trim().isNotEmpty) {
                        _sendTextToPc(val.trim());
                        _quickSendController.clear();
                      }
                    },
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  icon: const Icon(Icons.send_rounded, size: 18),
                  tooltip: 'Beam to PC Clipboard',
                  style: IconButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  onPressed: () {
                    final text = _quickSendController.text.trim();
                    if (text.isNotEmpty) {
                      _sendTextToPc(text);
                      _quickSendController.clear();
                    }
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDiscoverySection(
    ThemeData theme,
    ColorScheme colorScheme,
    bool isConnecting,
  ) {
    final servers = _discoveredServers.values.toList();

    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      elevation: 1,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header with scan indicator
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.wifi_find_rounded,
                      size: 20,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Wi-Fi PC Detection',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                if (_isScanning)
                  Row(
                    children: [
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        'Scanning...',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.primary,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  )
                else
                  TextButton.icon(
                    onPressed: _startWifiScan,
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('Rescan'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),

            // Discovered Servers List
            if (servers.isNotEmpty) ...[
              Column(
                children: servers.map((server) {
                  return Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: colorScheme.primary.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: colorScheme.primaryContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(
                            Icons.desktop_windows_rounded,
                            color: colorScheme.onPrimaryContainer,
                            size: 24,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                server.name,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 15,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${server.ip}:${server.port}',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        FilledButton.icon(
                          onPressed: isConnecting
                              ? null
                              : () => _connectToServer(server),
                          style: FilledButton.styleFrom(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                          ),
                          icon: isConnecting
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.link_rounded, size: 18),
                          label: Text(isConnecting ? 'Connecting' : 'Connect'),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ] else ...[
              // Scanning / No PC detected status
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  children: [
                    FadeTransition(
                      opacity: _pulseController,
                      child: Icon(
                        Icons.wifi_tethering_rounded,
                        size: 36,
                        color: colorScheme.primary.withValues(alpha: 0.7),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _isScanning
                          ? 'Searching Wi-Fi for your PC...'
                          : 'No TextCast PC detected yet',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Ensure TextCast Server is running on your PC and both devices are connected to the same Wi-Fi.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // Fallback: Collapsible Manual IP Entry
            const SizedBox(height: 8),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                setState(() {
                  _showManualEntry = !_showManualEntry;
                });
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      _showManualEntry ? 'Hide Manual IP' : 'Enter IP Manually',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Icon(
                      _showManualEntry
                          ? Icons.keyboard_arrow_up_rounded
                          : Icons.keyboard_arrow_down_rounded,
                      size: 16,
                      color: colorScheme.primary,
                    ),
                  ],
                ),
              ),
            ),

            if (_showManualEntry) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _manualIpController,
                      keyboardType: TextInputType.datetime,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        labelText: 'PC Server IP Address',
                        hintText: 'e.g. 192.168.1.100',
                        prefixIcon: const Icon(Icons.lan_rounded),
                        suffixText: ':$_defaultWsPort',
                        filled: true,
                        fillColor: theme.cardColor.withValues(alpha: 0.5),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                      ),
                      onSubmitted: (_) => _connectManual(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: isConnecting ? null : _connectManual,
                    style: FilledButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    ),
                    child: const Text('Connect'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryCard(BuildContext context, ClipboardItem item, int index) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isFromPc = item.direction == SyncDirection.pcToPhone;

    return Card(
      elevation: 0.5,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: isFromPc
              ? colorScheme.outlineVariant.withValues(alpha: 0.4)
              : Colors.purple.withValues(alpha: 0.3),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _copyItem(item),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: double.infinity,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: isFromPc
                              ? colorScheme.primaryContainer
                              : Colors.purple.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isFromPc ? Icons.laptop_chromebook_rounded : Icons.smartphone_rounded,
                              size: 13,
                              color: isFromPc ? colorScheme.onPrimaryContainer : Colors.purpleAccent,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              isFromPc ? 'PC ➔ Phone' : 'Phone ➔ PC',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: isFromPc ? colorScheme.onPrimaryContainer : Colors.purpleAccent,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _formatTime(item.timestamp),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${item.text.length} chars',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.outline,
                          fontSize: 11,
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Beam to PC button
                      IconButton(
                        icon: const Icon(Icons.upload_rounded, size: 18),
                        tooltip: 'Send to PC Clipboard',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () => _sendTextToPc(item.text),
                      ),
                      const SizedBox(width: 10),
                      // Copy to phone button
                      IconButton(
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        tooltip: 'Copy to Phone',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () => _copyItem(item),
                      ),
                    ],
                  ),
                ],
                ),
              ),
              const SizedBox(height: 8),
              SelectableText(
                item.text,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontFamily: 'monospace',
                  height: 1.4,
                ),
                maxLines: 6,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(ThemeData theme, ColorScheme colorScheme, bool isConnected) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colorScheme.primaryContainer.withValues(alpha: 0.4),
              ),
              child: Icon(
                isConnected ? Icons.sync_alt_rounded : Icons.wifi_off_rounded,
                size: 56,
                color: colorScheme.primary,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              isConnected ? '2-Way Sync Active!' : 'Not Connected',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              isConnected
                  ? '• Press Ctrl+C on PC -> instantly copies to this phone.\n• Copy any text on your phone -> instantly copied to your PC clipboard!'
                  : 'Start TextCast Server on your PC. When it appears in the detected list above, tap Connect.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
