import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Builds an [ImageProvider] for a frame URL.
typedef ViewerImageProviderBuilder = ImageProvider<Object> Function(
  String imageUrl, {
  int? maxWidth,
  int? maxHeight,
});

/// Warms a frame URL in the cache before it is displayed.
typedef ViewerCacheWarmer = Future<void> Function(
  String imageUrl, {
  int? maxWidth,
  int? maxHeight,
});

/// Builds the loading state while frames are being prepared.
typedef ImageViewer360LoadingBuilder = Widget Function(
  BuildContext context, {
  required int readyFrameCount,
  required int totalFrameCount,
  required double? progress,
});

/// Displays a sequence of images as a draggable, zoomable 360-degree viewer.
class ImageViewer360 extends StatefulWidget {
  /// Frame URLs in display order.
  final List<String> imageUrls;

  /// Horizontal drag distance required before moving to the next frame.
  final double dragSensitivity;

  /// Time between autoplay frame changes.
  final Duration autoPlayInterval;

  /// Minimum number of available frames required before autoplay can start.
  final int minBufferToPlay;

  /// How many nearby frames to keep decoded around the current index.
  final int prefetchAhead;

  /// Builds the frame image provider.
  final ViewerImageProviderBuilder? imageProviderBuilder;

  /// Warms frame files in the cache before display.
  final ViewerCacheWarmer? cacheWarmer;

  /// Frames that should be treated as ready before preloading starts.
  ///
  /// This is mainly useful in tests or when the caller has already prepared
  /// image providers externally.
  final Set<int>? initiallyReadyIndices;

  /// Called whenever the visible frame index changes.
  final ValueChanged<int>? onFrameChanged;

  /// Custom loading state builder.
  final ImageViewer360LoadingBuilder? loadingBuilder;

  /// Custom empty state builder for an empty [imageUrls] list.
  final WidgetBuilder? emptyBuilder;

  /// Custom placeholder for failed or unavailable frames.
  final WidgetBuilder? placeholderBuilder;

  /// Background color behind the frame image.
  final Color backgroundColor;

  /// Whether to render previous, play/pause, and next controls.
  final bool showControls;

  /// How the current frame should fit inside the viewer.
  final BoxFit fit;

  /// Minimum zoom scale.
  final double minScale;

  /// Maximum zoom scale.
  final double maxScale;

  /// Whether the user can pan while zoomed.
  final bool panEnabled;

  /// Creates a 360-degree image viewer.
  const ImageViewer360({
    super.key,
    required this.imageUrls,
    this.dragSensitivity = 5.0,
    this.autoPlayInterval = const Duration(milliseconds: 500),
    this.minBufferToPlay = 6,
    this.prefetchAhead = 6,
    this.imageProviderBuilder,
    this.cacheWarmer,
    this.initiallyReadyIndices,
    this.onFrameChanged,
    this.loadingBuilder,
    this.emptyBuilder,
    this.placeholderBuilder,
    this.backgroundColor = Colors.white,
    this.showControls = true,
    this.fit = BoxFit.contain,
    this.minScale = 1.0,
    this.maxScale = 4.0,
    this.panEnabled = true,
  })  : assert(dragSensitivity > 0, 'dragSensitivity must be greater than 0'),
        assert(minBufferToPlay > 0, 'minBufferToPlay must be greater than 0'),
        assert(prefetchAhead >= 0, 'prefetchAhead must not be negative'),
        assert(minScale > 0, 'minScale must be greater than 0'),
        assert(maxScale >= minScale, 'maxScale must be >= minScale');

  @override
  State<ImageViewer360> createState() => _ImageViewer360State();
}

class _ImageViewer360State extends State<ImageViewer360> {
  static const int _bootstrapFrameCount = 3;
  static const int _maxConcurrentDecodedPrefetches = 2;
  static const int _maxConcurrentDiskWarms = 1;

  final Queue<int> _decodedPrefetchQueue = Queue<int>();
  final Queue<int> _diskWarmQueue = Queue<int>();
  final Set<int> _queuedDecodedPrefetches = <int>{};
  final Set<int> _queuedDiskWarms = <int>{};
  final Set<int> _inflightDecodedFrames = <int>{};
  final Set<int> _inflightDiskWarms = <int>{};
  final Set<int> _ready = <int>{};
  final Set<int> _failed = <int>{};
  final Set<int> _diskWarmed = <int>{};
  final Map<int, ImageProvider<Object>> _providers =
      <int, ImageProvider<Object>>{};

  Timer? _autoPlayTimer;

  int _currentIndex = 0;
  int? _pendingIndex;
  int? _cacheWidth;
  int? _cacheHeight;
  int _activeDecodedPrefetches = 0;
  int _activeDiskWarms = 0;
  int _loadGeneration = 0;
  double _accumulatedDrag = 0;
  bool _hasStartedPreload = false;
  bool _isInitialReady = false;
  bool _isBuffering = false;
  bool _isPlaying = false;

  int get _availableFrameCount => _ready.length + _failed.length;

  int get _requiredFramesToPlay {
    return math.min(widget.minBufferToPlay, widget.imageUrls.length);
  }

  bool get _canPlay => _availableFrameCount >= _requiredFramesToPlay;

  @override
  void initState() {
    super.initState();
    _primeInitialReadyFrames();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateDecodeTarget();
    _ensurePreloadingStarted();
  }

  @override
  void didUpdateWidget(covariant ImageViewer360 oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.imageUrls, widget.imageUrls)) {
      _resetViewerState();
      _updateDecodeTarget();
      _ensurePreloadingStarted();
    }
  }

  @override
  void dispose() {
    _autoPlayTimer?.cancel();
    super.dispose();
  }

  void _ensurePreloadingStarted() {
    if (_hasStartedPreload ||
        widget.imageUrls.isEmpty ||
        widget.initiallyReadyIndices != null) {
      return;
    }
    _hasStartedPreload = true;
    final generation = _loadGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _loadGeneration) {
        return;
      }
      _startPreloading(generation);
    });
  }

  void _resetViewerState() {
    _loadGeneration += 1;
    _autoPlayTimer?.cancel();
    _autoPlayTimer = null;
    _decodedPrefetchQueue.clear();
    _diskWarmQueue.clear();
    _queuedDecodedPrefetches.clear();
    _queuedDiskWarms.clear();
    _inflightDecodedFrames.clear();
    _inflightDiskWarms.clear();
    _ready.clear();
    _failed.clear();
    _diskWarmed.clear();
    _providers.clear();
    _currentIndex = 0;
    _pendingIndex = null;
    _activeDecodedPrefetches = 0;
    _activeDiskWarms = 0;
    _accumulatedDrag = 0;
    _hasStartedPreload = false;
    _isInitialReady = false;
    _isBuffering = false;
    _isPlaying = false;
    _primeInitialReadyFrames();
  }

  void _primeInitialReadyFrames() {
    final initialIndices = widget.initiallyReadyIndices;
    if (initialIndices == null) {
      return;
    }

    for (final index in initialIndices) {
      if (_canUseIndex(index)) {
        _ready.add(index);
      }
    }
    _isInitialReady = _isFrameAvailable(_currentIndex);
    if (_isInitialReady) {
      _notifyFrameChanged(_currentIndex);
    }
  }

  void _notifyFrameChanged(int index) {
    widget.onFrameChanged?.call(index);
  }

  void _updateDecodeTarget() {
    final mediaQuery = MediaQuery.of(context);
    final size = mediaQuery.size;
    final availableHeight = math.max(
      size.height - mediaQuery.padding.vertical - 96,
      240.0,
    );
    final devicePixelRatio = mediaQuery.devicePixelRatio;

    _cacheWidth = _clampToInt(size.width * devicePixelRatio * 1.25, 720, 1800);
    _cacheHeight =
        _clampToInt(availableHeight * devicePixelRatio * 1.25, 960, 2200);
  }

  void _startPreloading(int generation) {
    if (widget.imageUrls.isEmpty) {
      return;
    }

    final bootstrapIndices = _buildPriorityOrder(
      center: _currentIndex,
      includeCenter: true,
      maxItems: math.min(widget.imageUrls.length, _bootstrapFrameCount),
    );

    for (final index in bootstrapIndices) {
      if (index == _currentIndex) {
        unawaited(_preloadIndex(index, generation: generation));
      } else {
        _scheduleDecodedPrefetch(
          index,
          generation: generation,
          prioritize: true,
        );
      }
    }

    _queueDecodedFramesAround(_currentIndex, generation: generation);
    _queueDiskWarmup(
      skipIndices: bootstrapIndices.toSet(),
      generation: generation,
    );
  }

  void _queueDecodedFramesAround(int centerIndex, {required int generation}) {
    final totalNeighbors = widget.imageUrls.length > 1
        ? math.min(widget.prefetchAhead, widget.imageUrls.length - 1)
        : 0;
    if (totalNeighbors == 0) {
      return;
    }

    final indices = _buildPriorityOrder(
      center: centerIndex,
      includeCenter: false,
      maxItems: totalNeighbors,
    );
    for (final index in indices) {
      _scheduleDecodedPrefetch(index, generation: generation);
    }
  }

  void _queueDiskWarmup({
    required Set<int> skipIndices,
    required int generation,
  }) {
    final indices = _buildPriorityOrder(
      center: _currentIndex,
      includeCenter: false,
    );
    for (final index in indices) {
      if (skipIndices.contains(index)) {
        continue;
      }
      _scheduleDiskWarmup(index, generation: generation);
    }
  }

  void _scheduleDecodedPrefetch(
    int index, {
    required int generation,
    bool prioritize = false,
  }) {
    if (!_shouldQueueDecodedPrefetch(index) || generation != _loadGeneration) {
      return;
    }

    _queuedDecodedPrefetches.add(index);
    if (prioritize) {
      _decodedPrefetchQueue.addFirst(index);
    } else {
      _decodedPrefetchQueue.addLast(index);
    }
    _drainDecodedPrefetchQueue(generation);
  }

  bool _shouldQueueDecodedPrefetch(int index) {
    return !_ready.contains(index) &&
        !_failed.contains(index) &&
        !_queuedDecodedPrefetches.contains(index) &&
        !_inflightDecodedFrames.contains(index);
  }

  void _drainDecodedPrefetchQueue(int generation) {
    while (_activeDecodedPrefetches < _maxConcurrentDecodedPrefetches &&
        _decodedPrefetchQueue.isNotEmpty &&
        generation == _loadGeneration) {
      final index = _decodedPrefetchQueue.removeFirst();
      _queuedDecodedPrefetches.remove(index);
      _activeDecodedPrefetches += 1;
      unawaited(
        _preloadIndex(index, generation: generation).whenComplete(() {
          if (!mounted || generation != _loadGeneration) {
            return;
          }
          if (_activeDecodedPrefetches > 0) {
            _activeDecodedPrefetches -= 1;
          }
          _drainDecodedPrefetchQueue(generation);
        }),
      );
    }
  }

  void _scheduleDiskWarmup(int index, {required int generation}) {
    if (_diskWarmed.contains(index) ||
        _ready.contains(index) ||
        _failed.contains(index) ||
        _queuedDiskWarms.contains(index) ||
        _inflightDiskWarms.contains(index) ||
        generation != _loadGeneration) {
      return;
    }

    _queuedDiskWarms.add(index);
    _diskWarmQueue.addLast(index);
    _drainDiskWarmQueue(generation);
  }

  void _drainDiskWarmQueue(int generation) {
    while (_activeDiskWarms < _maxConcurrentDiskWarms &&
        _diskWarmQueue.isNotEmpty &&
        generation == _loadGeneration) {
      final index = _diskWarmQueue.removeFirst();
      _queuedDiskWarms.remove(index);
      _activeDiskWarms += 1;
      unawaited(
        _warmFrameOnDisk(index, generation: generation).whenComplete(() {
          if (!mounted || generation != _loadGeneration) {
            return;
          }
          if (_activeDiskWarms > 0) {
            _activeDiskWarms -= 1;
          }
          _drainDiskWarmQueue(generation);
        }),
      );
    }
  }

  Future<void> _warmFrameOnDisk(int index, {required int generation}) async {
    if (generation != _loadGeneration || !_canUseIndex(index)) {
      return;
    }

    _inflightDiskWarms.add(index);
    try {
      await _cacheWarmer(
        widget.imageUrls[index],
        maxWidth: _cacheWidth,
        maxHeight: _cacheHeight,
      );
      if (!mounted || generation != _loadGeneration) {
        return;
      }
      _diskWarmed.add(index);
    } catch (_) {
      // Disk warming is best-effort only.
    } finally {
      _inflightDiskWarms.remove(index);
    }
  }

  Future<void> _preloadIndex(int index, {required int generation}) async {
    if (generation != _loadGeneration || !_canUseIndex(index)) {
      return;
    }
    if (_ready.contains(index) ||
        _failed.contains(index) ||
        _inflightDecodedFrames.contains(index)) {
      return;
    }

    final wasPlayable = _canPlay;
    _inflightDecodedFrames.add(index);

    try {
      await precacheImage(_providerFor(index), context);
      if (mounted && generation == _loadGeneration) {
        _ready.add(index);
        _diskWarmed.add(index);
      }
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        _failed.add(index);
      }
    }

    _inflightDecodedFrames.remove(index);

    if (!mounted || generation != _loadGeneration) {
      return;
    }

    final shouldReveal = !_isInitialReady && _isFrameAvailable(_currentIndex);
    final shouldAdvanceToPending =
        _pendingIndex != null && _isFrameAvailable(_pendingIndex!);
    final isPlayable = _canPlay;
    final shouldRefresh = shouldReveal ||
        shouldAdvanceToPending ||
        !_isInitialReady ||
        wasPlayable != isPlayable;

    if (shouldRefresh) {
      int? nextVisibleFrame;
      setState(() {
        if (shouldReveal) {
          _isInitialReady = true;
          nextVisibleFrame = _currentIndex;
        }
        if (shouldAdvanceToPending) {
          _currentIndex = _pendingIndex!;
          _pendingIndex = null;
          _isBuffering = false;
          nextVisibleFrame = _currentIndex;
        } else if (_pendingIndex == null && isPlayable) {
          _isBuffering = false;
        }
      });

      if (nextVisibleFrame != null) {
        _notifyFrameChanged(nextVisibleFrame!);
      }
    }

    if (shouldAdvanceToPending) {
      _queueDecodedFramesAround(_currentIndex, generation: generation);
    }
  }

  bool _canUseIndex(int index) {
    return widget.imageUrls.isNotEmpty &&
        index >= 0 &&
        index < widget.imageUrls.length;
  }

  bool _isFrameAvailable(int index) {
    return _ready.contains(index) || _failed.contains(index);
  }

  ImageProvider<Object> _providerFor(int index) {
    return _providers.putIfAbsent(
      index,
      () => _imageProviderBuilder(
        widget.imageUrls[index],
        maxWidth: _cacheWidth,
        maxHeight: _cacheHeight,
      ),
    );
  }

  ViewerImageProviderBuilder get _imageProviderBuilder {
    return widget.imageProviderBuilder ??
        (
          String imageUrl, {
          int? maxWidth,
          int? maxHeight,
        }) {
          return CachedNetworkImageProvider(
            imageUrl,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
          );
        };
  }

  ViewerCacheWarmer get _cacheWarmer {
    return widget.cacheWarmer ??
        (
          String imageUrl, {
          int? maxWidth,
          int? maxHeight,
        }) async {
          await for (final response in DefaultCacheManager().getImageFile(
            imageUrl,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
          )) {
            if (response is FileInfo) {
              return;
            }
          }
        };
  }

  List<int> _buildPriorityOrder({
    required int center,
    required bool includeCenter,
    int? maxItems,
  }) {
    final total = widget.imageUrls.length;
    if (total == 0) {
      return const <int>[];
    }

    final result = <int>[];
    final seen = <int>{};

    void addIndex(int rawIndex) {
      if (maxItems != null && result.length >= maxItems) {
        return;
      }
      final normalized = _normalizeIndex(rawIndex);
      if (seen.add(normalized)) {
        result.add(normalized);
      }
    }

    if (includeCenter) {
      addIndex(center);
    }

    for (var step = 1; result.length < total; step++) {
      addIndex(center + step);
      addIndex(center - step);
      if (maxItems != null && result.length >= maxItems) {
        break;
      }
    }

    return result;
  }

  int _normalizeIndex(int index) {
    final total = widget.imageUrls.length;
    final normalized = index % total;
    return normalized < 0 ? normalized + total : normalized;
  }

  bool _changeImage(int direction) {
    if (!_isInitialReady || widget.imageUrls.length < 2 || _isBuffering) {
      return false;
    }

    final targetIndex = _normalizeIndex(_currentIndex + direction);
    final generation = _loadGeneration;

    if (_isFrameAvailable(targetIndex)) {
      setState(() {
        _currentIndex = targetIndex;
        _pendingIndex = null;
        _isBuffering = false;
      });
      _notifyFrameChanged(targetIndex);
      _queueDecodedFramesAround(_currentIndex, generation: generation);
      return true;
    }

    _pendingIndex = targetIndex;
    _scheduleDecodedPrefetch(
      targetIndex,
      generation: generation,
      prioritize: true,
    );
    _queueDecodedFramesAround(targetIndex, generation: generation);
    setState(() => _isBuffering = true);
    return false;
  }

  void _handleDrag(DragUpdateDetails details) {
    final delta = details.primaryDelta;
    if (delta == null || widget.imageUrls.length < 2) {
      return;
    }

    _accumulatedDrag += delta;
    final steps = (_accumulatedDrag / widget.dragSensitivity).truncate();
    if (steps == 0) {
      return;
    }

    final direction = steps > 0 ? -1 : 1;
    final stepCount = steps.abs();

    for (var i = 0; i < stepCount; i++) {
      if (!_changeImage(direction)) {
        _accumulatedDrag = 0;
        return;
      }
    }

    _accumulatedDrag -= steps * widget.dragSensitivity;
  }

  void _togglePlay() {
    if (!_canPlay) {
      final generation = _loadGeneration;
      _queueDecodedFramesAround(_currentIndex, generation: generation);
      if (!_isBuffering) {
        setState(() => _isBuffering = true);
      }
      return;
    }

    setState(() {
      _isPlaying = !_isPlaying;
    });

    _autoPlayTimer?.cancel();
    if (_isPlaying) {
      _autoPlayTimer = Timer.periodic(widget.autoPlayInterval, (_) {
        if (!mounted || !_isPlaying) {
          return;
        }
        _changeImage(1);
      });
    }
  }

  void _next() => _changeImage(1);

  void _previous() => _changeImage(-1);

  @override
  Widget build(BuildContext context) {
    if (widget.imageUrls.isEmpty) {
      return widget.emptyBuilder?.call(context) ?? const _EmptyViewerState();
    }

    return Column(
      children: [
        Expanded(
          child: GestureDetector(
            onHorizontalDragUpdate: _handleDrag,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(color: widget.backgroundColor),
                  child: _isInitialReady ? _viewer() : _loadingState(),
                ),
                if (_isInitialReady && _isBuffering)
                  const Positioned(
                    top: 16,
                    right: 16,
                    child: _BufferingIndicator(),
                  ),
              ],
            ),
          ),
        ),
        if (widget.showControls)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.skip_previous),
                  onPressed: widget.imageUrls.length > 1 ? _previous : null,
                  iconSize: 36,
                ),
                IconButton(
                  icon: Icon(_isPlaying ? Icons.pause : Icons.play_arrow),
                  onPressed: _togglePlay,
                  iconSize: 36,
                  color: _canPlay ? null : Theme.of(context).disabledColor,
                ),
                IconButton(
                  icon: const Icon(Icons.skip_next),
                  onPressed: widget.imageUrls.length > 1 ? _next : null,
                  iconSize: 36,
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _loadingState() {
    final total = widget.imageUrls.length;
    final readyCount = _availableFrameCount.clamp(0, total);
    final progress = total == 0 ? null : readyCount / total;
    final loadingBuilder = widget.loadingBuilder;

    if (loadingBuilder != null) {
      return loadingBuilder(
        context,
        readyFrameCount: readyCount,
        totalFrameCount: total,
        progress: progress,
      );
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          key: const ValueKey('viewer-loading-indicator'),
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 48,
              height: 48,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(height: 20),
            Text(
              'Loading 360 view...',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            LinearProgressIndicator(
              value: progress == 0 ? null : progress,
              minHeight: 6,
            ),
            const SizedBox(height: 8),
            Text(
              '$readyCount of $total frames ready',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _viewer() {
    if (_failed.contains(_currentIndex)) {
      return _placeholderImage();
    }

    return RepaintBoundary(
      child: InteractiveViewer(
        maxScale: widget.maxScale,
        minScale: widget.minScale,
        panEnabled: widget.panEnabled,
        child: Center(
          child: Image(
            // Keeping the same Image state alive allows gapless playback to
            // suppress flashes during autoplay frame swaps.
            image: _providerFor(_currentIndex),
            fit: widget.fit,
            gaplessPlayback: true,
            filterQuality: FilterQuality.low,
            errorBuilder: (context, error, stackTrace) => _placeholderImage(),
          ),
        ),
      ),
    );
  }

  Widget _placeholderImage() {
    return widget.placeholderBuilder?.call(context) ??
        Center(
          child: Icon(
            Icons.broken_image_outlined,
            size: 64,
            color: Theme.of(context).colorScheme.outline,
          ),
        );
  }

  int _clampToInt(double value, int minValue, int maxValue) {
    return value.round().clamp(minValue, maxValue).toInt();
  }
}

class _BufferingIndicator extends StatelessWidget {
  const _BufferingIndicator();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      key: const ValueKey('viewer-buffering-indicator'),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface.withAlpha(230),
        borderRadius: BorderRadius.circular(14),
        boxShadow: kElevationToShadow[2],
      ),
      child: const Padding(
        padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2.2),
        ),
      ),
    );
  }
}

class _EmptyViewerState extends StatelessWidget {
  const _EmptyViewerState();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Text('No 360 images available'),
    );
  }
}
