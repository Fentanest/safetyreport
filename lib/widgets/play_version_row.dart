import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../community/update_requirement.dart' show playStoreUrl;
import '../services/play_update_status.dart';

class PlayVersionRow extends StatefulWidget {
  const PlayVersionRow({super.key, required this.version, this.status});
  final String version;
  final PlayUpdateStatus? status;
  @override
  State<PlayVersionRow> createState() => _PlayVersionRowState();
}

class _PlayVersionRowState extends State<PlayVersionRow>
    with WidgetsBindingObserver {
  PlayUpdateStatus get status => widget.status ?? PlayUpdateStatus.shared;
  bool get foreground =>
      mounted &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      [
        null,
        AppLifecycleState.resumed,
      ].contains(_lifecycle ?? WidgetsBinding.instance.lifecycleState);
  AppLifecycleState? _lifecycle;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) status.refresh(foreground: foreground);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 앞에 보이는 상태가 바뀌면 버튼의 눌림 가능 여부도 다시 그린다.
    _lifecycle = state;
    if (mounted) setState(() {});
    if (state == AppLifecycleState.resumed) {
      status.refresh(foreground: foreground);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: status,
    builder: (context, _) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              const Text('앱 버전'),
              Text(widget.version.isEmpty ? '...' : 'v${widget.version}'),
              Text(status.label),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Google Play에서 이 휴대폰에 제공하는 버전을 확인해요.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (status.message != null) Text(status.message!),
          if (status.state == PlayVersionState.available)
            TextButton(
              onPressed: status.busy || !foreground
                  ? null
                  : () async {
                      if (status.flexibleAllowed) {
                        await status.startDownload();
                      } else {
                        await status.openStore(
                          () => launchUrl(
                            Uri.parse(playStoreUrl),
                            mode: LaunchMode.externalApplication,
                          ),
                        );
                      }
                    },
              child: const Text('업데이트'),
            ),
          if (status.state == PlayVersionState.downloaded)
            TextButton(
              onPressed: status.busy || !foreground
                  ? null
                  : status.installDownloaded,
              child: const Text('설치하고 다시 시작'),
            ),
        ],
      ),
    ),
  );
}
