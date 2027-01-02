import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import 'apple_back_button.dart';

class MediaViewerScreen extends StatefulWidget {
  final String filePath;
  final String fileName;

  const MediaViewerScreen({
    super.key,
    required this.filePath,
    required this.fileName,
  });

  static bool canPreview(String name) => isImage(name) || _isVideo(name);

  static bool isImage(String name) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    return _imageExtensions.contains(ext);
  }

  static bool _isVideo(String name) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    return _videoExtensions.contains(ext);
  }

  static const _imageExtensions = {
    'avif',
    'bmp',
    'gif',
    'heic',
    'heif',
    'jpe',
    'jpeg',
    'jpg',
    'png',
    'tif',
    'tiff',
    'webp',
  };
  static const _videoExtensions = {
    '3g2',
    '3gp',
    'avi',
    'f4v',
    'flv',
    'm2ts',
    'm4v',
    'mkv',
    'mov',
    'mp4',
    'mpeg',
    'mpg',
    'mts',
    'ogv',
    'qt',
    'ts',
    'vob',
    'webm',
    'wmv',
  };

  @override
  State<MediaViewerScreen> createState() => _MediaViewerScreenState();
}

class _MediaViewerScreenState extends State<MediaViewerScreen> {
  VideoPlayerController? _video;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (MediaViewerScreen._isVideo(widget.fileName)) {
      _initializeVideo();
    }
  }

  Future<void> _initializeVideo() async {
    final controller = VideoPlayerController.file(File(widget.filePath));
    _video = controller;
    try {
      await controller.initialize();
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted)
        setState(
          () => _error =
              'This video format or codec is not supported on this device. $error',
        );
    }
  }

  @override
  void dispose() {
    _video?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final video = _video;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: MediaViewerAppBar(title: widget.fileName),
      backgroundColor: const Color(0xFF111116),
      body: Center(
        child: _error != null
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center,
                ),
              )
            : video != null
            ? !video.value.isInitialized
                  ? const CircularProgressIndicator()
                  : FileBeamVideoStage(
                      controller: video,
                      controls: FileBeamVideoControls(controller: video),
                    )
            : InteractiveViewer(
                child: Image.file(
                  File(widget.filePath),
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.broken_image_outlined,
                        size: 48,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Unable to display image',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

class MediaViewerAppBar extends StatelessWidget implements PreferredSizeWidget {
  final String title;
  final VoidCallback? onShare;

  const MediaViewerAppBar({super.key, required this.title, this.onShare});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AppBar(
      leading: fileBeamBackButton(context),
      backgroundColor: cs.surface,
      foregroundColor: cs.onSurface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      titleSpacing: 4,
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.titleMedium
            ?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.2),
      ),
      actions: [
        if (onShare != null)
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: IconButton.filledTonal(
              tooltip: 'Share',
              onPressed: onShare,
              icon: const Icon(Icons.ios_share_rounded),
            ),
          ),
      ],
    );
  }
}

/// Fills the available viewer height with the video and overlays animated,
/// semi-transparent controls. Tapping the video toggles the controls.
class FileBeamVideoStage extends StatefulWidget {
  final VideoPlayerController controller;
  final Widget controls;

  const FileBeamVideoStage({
    super.key,
    required this.controller,
    required this.controls,
  });

  @override
  State<FileBeamVideoStage> createState() => _FileBeamVideoStageState();
}

class _FileBeamVideoStageState extends State<FileBeamVideoStage> {
  bool _controlsVisible = true;
  bool _lastPlaying = false;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _lastPlaying = widget.controller.value.isPlaying;
    widget.controller.addListener(_onVideoChanged);
    if (_lastPlaying) _scheduleHide();
  }

  @override
  void didUpdateWidget(covariant FileBeamVideoStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onVideoChanged);
      widget.controller.addListener(_onVideoChanged);
      _lastPlaying = widget.controller.value.isPlaying;
      if (_lastPlaying) _scheduleHide();
    }
  }

  void _onVideoChanged() {
    final playing = widget.controller.value.isPlaying;
    if (playing == _lastPlaying) return;
    _lastPlaying = playing;
    if (!playing) {
      _hideTimer?.cancel();
      if (mounted) setState(() => _controlsVisible = true);
    } else {
      _scheduleHide();
    }
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && widget.controller.value.isPlaying) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible && widget.controller.value.isPlaying) {
      _scheduleHide();
    } else {
      _hideTimer?.cancel();
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    widget.controller.removeListener(_onVideoChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.controller.value.size;
    return Stack(
      fit: StackFit.expand,
      children: [
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _toggleControls,
          child: Center(
            child: size.isEmpty
                ? VideoPlayer(widget.controller)
                : FittedBox(
                    fit: BoxFit.contain,
                    child: SizedBox(
                      width: size.width,
                      height: size.height,
                      child: VideoPlayer(widget.controller),
                    ),
                  ),
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: IgnorePointer(
            ignoring: !_controlsVisible,
            child: AnimatedSlide(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              offset: _controlsVisible ? Offset.zero : const Offset(0, 0.16),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
                opacity: _controlsVisible ? 0.9 : 0,
                child: widget.controls,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Compact Material 3 playback controls shared by the media viewer and vault.
class FileBeamVideoControls extends StatelessWidget {
  final VideoPlayerController controller;

  const FileBeamVideoControls({super.key, required this.controller});

  static String _time(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }

  Future<void> _seek(Duration amount) async {
    final value = controller.value;
    final target = value.position + amount;
    await controller.seekTo(
      target < Duration.zero
          ? Duration.zero
          : target > value.duration
          ? value.duration
          : target,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Card(
        margin: EdgeInsets.zero,
        color: cs.surfaceContainerLow.withValues(alpha: 0.88),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        child: ValueListenableBuilder<VideoPlayerValue>(
          valueListenable: controller,
          builder: (context, value, _) {
            final durationMs = value.duration.inMilliseconds.toDouble();
            final max = durationMs > 0 ? durationMs : 1.0;
            final position = value.position.inMilliseconds
                .toDouble()
                .clamp(0.0, max)
                .toDouble();
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Slider(
                    value: position,
                    max: max,
                    onChanged: durationMs <= 0
                        ? null
                        : (next) => controller.seekTo(
                            Duration(milliseconds: next.round()),
                          ),
                  ),
                  Row(
                    children: [
                      Text(
                        _time(value.position),
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      const Spacer(),
                      Text(
                        _time(value.duration),
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        tooltip: 'Back 10 seconds',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _seek(const Duration(seconds: -10)),
                        icon: const Icon(Icons.replay_10_rounded),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filledTonal(
                        tooltip: value.isPlaying ? 'Pause' : 'Play',
                        onPressed: () => value.isPlaying
                            ? controller.pause()
                            : controller.play(),
                        icon: Icon(
                          value.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: 'Forward 10 seconds',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _seek(const Duration(seconds: 10)),
                        icon: const Icon(Icons.forward_10_rounded),
                      ),
                      const SizedBox(width: 18),
                      PopupMenuButton<double>(
                        tooltip: 'Playback speed',
                        initialValue: value.playbackSpeed,
                        onSelected: controller.setPlaybackSpeed,
                        itemBuilder: (_) => [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
                            .map(
                              (speed) => PopupMenuItem(
                                value: speed,
                                child: Text('${speed}×'),
                              ),
                            )
                            .toList(),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 10,
                          ),
                          child: Text(
                            '${value.playbackSpeed}×',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
