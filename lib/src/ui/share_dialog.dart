import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rust/api/types.dart';

/// Share the library with phones, tablets and other computers on the home Wi-Fi.
Future<void> showShareDialog(BuildContext context, AppState state) {
  state.loadShare();
  return showDialog(
    context: context,
    builder: (_) => ListenableBuilder(
      listenable: state,
      builder: (context, _) => _ShareDialog(state: state),
    ),
  );
}

class _ShareDialog extends StatelessWidget {
  const _ShareDialog({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final share = state.share;
    final on = share?.sharing ?? false;
    return AlertDialog(
      icon: const Icon(Icons.wifi_tethering),
      title: const Text('Share on your Wi-Fi'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Phones, tablets and other computers on the same Wi-Fi can read and '
              'search your books in their web browser. No app or internet needed.',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 16),
            if (share == null || state.shareBusy)
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: CircularProgressIndicator(),
                ),
              )
            else if (on && share.url.isNotEmpty) ...[
              Center(child: QrCode(share: share, size: 200)),
              const SizedBox(height: 12),
              Center(
                child: Text(
                  'Scan with the phone\'s camera, or open this address:',
                  style: theme.textTheme.bodySmall,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SelectableText(
                    share.url,
                    style: theme.textTheme.titleLarge?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy the address',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: share.url));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Address copied')),
                      );
                    },
                    icon: const Icon(Icons.copy, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _Note(
                icon: Icons.shield_outlined,
                text:
                    'If Windows asks whether kiwix-serve may use the network, choose '
                    'Allow on private networks. If the phone can\'t connect, check it\'s on '
                    'the same Wi-Fi and that the network is set to Private in Windows.',
              ),
              _Note(
                icon: Icons.power_settings_new,
                text: 'Sharing stops when you close Libstow or press Stop sharing.',
              ),
            ] else ...[
              if (share.error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    share.error,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              _Note(
                icon: Icons.menu_book_outlined,
                text:
                    'Everyone on your Wi-Fi can read your books while sharing is on. '
                    'Nothing else on this PC is shared, and nobody can change anything.',
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
        if (on)
          FilledButton.tonalIcon(
            onPressed: state.shareBusy ? null : state.stopSharing,
            icon: const Icon(Icons.stop),
            label: const Text('Stop sharing'),
          )
        else
          FilledButton.icon(
            onPressed: share == null || state.shareBusy || !state.readerReady
                ? null
                : state.startSharing,
            icon: const Icon(Icons.wifi_tethering),
            label: const Text('Start sharing'),
          ),
      ],
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
        ],
      ),
    );
  }
}

/// A QR code drawn from the modules Rust made, always dark on white so cameras read it.
class QrCode extends StatelessWidget {
  const QrCode({super.key, required this.share, required this.size});

  final ShareStatus share;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      // The quiet border QR readers need: four modules wide.
      padding: EdgeInsets.all(
        share.qrWidth > 0 ? size / share.qrWidth * 4 : 12,
      ),
      child: CustomPaint(
        size: Size.square(size),
        painter: _QrPainter(share.qr, share.qrWidth),
      ),
    );
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.modules, this.width);

  final List<bool> modules;
  final int width;

  @override
  void paint(Canvas canvas, Size size) {
    if (width == 0 || modules.length < width * width) return;
    final cell = size.width / width;
    final paint = Paint()..color = Colors.black;
    for (var y = 0; y < width; y++) {
      for (var x = 0; x < width; x++) {
        if (modules[y * width + x]) {
          canvas.drawRect(
            Rect.fromLTWH(x * cell, y * cell, cell + 0.5, cell + 0.5),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) =>
      old.modules != modules || old.width != width;
}
