import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ai/encoding.dart';
import '../../core/attachments.dart';
import '../../core/i18n.dart';
import '../../core/paths.dart';
import '../theme.dart';
import '../widgets/image_viewer.dart';
import '../widgets/motion.dart';

/// Longest side of the decoded photo and of the exported crop.
const _maxImageSize = 4096;

/// Maximum decoded full-resolution images kept resident simultaneously in a
/// large batch so switching feels instant without risking memory spikes.
const _maxCachedDecodedImages = 12;

/// Room around the frame for grabbing its corners. The sides get a little
/// more than RikkaHub's 24 dp because Flutter cannot exclude the system back
/// gesture there, and a corner drag must not close the editor.
const _framePadding = EdgeInsets.symmetric(horizontal: 28, vertical: 24);
const _touchRadius = 24.0;
const _minFrameSize = 64.0;
const _maxZoom = 8.0;

const _scrimColor = Color(0x99000000);
const _lineColor = Colors.white;
const _shadowColor = Color(0x4D000000);

/// Crop ratios that can be picked at the bottom, the same list as RikkaHub.
enum CropAspect {
  free,
  original,
  square(1, 1),
  landscape(4, 3),
  portrait(3, 4),
  wide(16, 9),
  tall(9, 16);

  const CropAspect([this.width = 0, this.height = 0]);
  final int width;
  final int height;

  String get label => switch (this) {
    free => t('自由', 'Free'),
    original => t('原图', 'Original'),
    _ => '$width:$height',
  };
}

/// The parts of the frame that can be dragged: four corners and four edges,
/// each recording which sides of the frame it moves.
enum CropHandle {
  topLeft(movesLeft: true, movesTop: true),
  topRight(movesTop: true, movesRight: true),
  bottomRight(movesRight: true, movesBottom: true),
  bottomLeft(movesLeft: true, movesBottom: true),
  leftEdge(movesLeft: true),
  topEdge(movesTop: true),
  rightEdge(movesRight: true),
  bottomEdge(movesBottom: true);

  const CropHandle({this.movesLeft = false, this.movesTop = false, this.movesRight = false, this.movesBottom = false});
  final bool movesLeft;
  final bool movesTop;
  final bool movesRight;
  final bool movesBottom;
}

/// A frame drag that is springing back into the middle of the canvas.
class CropRefit {
  const CropRefit({
    required this.frame,
    required this.offset,
    required this.scale,
    required this.factor,
    required this.topLeft,
  });

  final Rect frame;
  final Offset offset;
  final double scale;

  /// How much the frame (and the photo with it) grows.
  final double factor;

  /// Where the frame's top-left corner ends up.
  final Offset topLeft;
}

/// Crop geometry in canvas pixels, after RikkaHub's `ImageCropState`.
///
/// The photo, turned clockwise by [quarterTurns], has its top-left corner at
/// [offset] and draws every source pixel as [scale] canvas pixels. The frame
/// always stays on the photo: dragging the photo pans and zooms it, dragging
/// the frame's corners or edges resizes the frame, and after such a drag the
/// frame grows back into the middle together with the photo.
class CropGeometry {
  CropGeometry({required this.sourceSize, this.lockedRatio});

  /// Decoded photo size, before any rotation.
  final Size sourceSize;

  /// Fixed width / height ratio (e.g. 1 for avatars); null allows any frame.
  final double? lockedRatio;

  int quarterTurns = 0;
  CropAspect aspect = CropAspect.free;
  Rect frame = Rect.zero;
  Offset offset = Offset.zero;
  double scale = 1;

  /// Whether anything differs from the freshly opened photo.
  bool modified = false;

  /// Where the frame may go: the canvas minus room for the corner handles.
  Rect area = Rect.zero;
  double minFrameSize = _minFrameSize;

  bool get isReady => !area.isEmpty && !frame.isEmpty;

  /// The photo after rotation, in source pixels.
  Size get imageSize => quarterTurns.isEven ? sourceSize : Size(sourceSize.height, sourceSize.width);

  Rect get imageRect => offset & (imageSize * scale);

  /// The ratio in effect; null while the frame is free.
  double? get ratio =>
      lockedRatio ??
      switch (aspect) {
        CropAspect.free => null,
        CropAspect.original => imageSize.width / imageSize.height,
        _ => aspect.width / aspect.height,
      };

  double get minScale => math.max(frame.width / imageSize.width, frame.height / imageSize.height);

  double get maxScale =>
      math.max(math.min(area.width / imageSize.width, area.height / imageSize.height) * _maxZoom, minScale);

  /// Whether this photo has an actual rotation or sub-crop that requires
  /// re-rendering on export, as opposed to an untouched full-frame original.
  bool get hasEffectiveEdit {
    if (!modified) return false;
    if (quarterTurns % 4 != 0) return true;
    if (!isReady) return false;
    final region = cropRect();
    return region.left > 0 ||
        region.top > 0 ||
        region.right < imageSize.width.round() ||
        region.bottom < imageSize.height.round();
  }

  /// Updates the canvas [area]. When the photo was already laid out and edited,
  /// preserves the active source crop region inside the new bounds so resizing
  /// or collapsing the filmstrip never drops a user's crop.
  bool layout(Rect area, {double minFrameSize = _minFrameSize}) {
    if (area == this.area) return false;
    final preserveCrop = isReady && modified;
    final srcFrame = preserveCrop
        ? Rect.fromLTRB(
            (frame.left - offset.dx) / scale,
            (frame.top - offset.dy) / scale,
            (frame.right - offset.dx) / scale,
            (frame.bottom - offset.dy) / scale,
          ).intersect(Offset.zero & imageSize)
        : Rect.zero;
    this.area = area;
    this.minFrameSize = minFrameSize;
    if (preserveCrop && !area.isEmpty && srcFrame.width > 0 && srcFrame.height > 0) {
      final r = srcFrame.width / srcFrame.height;
      final width = math.min(area.width, area.height * r);
      final height = width / r;
      frame = Rect.fromCenter(center: area.center, width: width, height: height);
      scale = (width / srcFrame.width).clamp(minScale, maxScale).toDouble();
      offset = frame.center - srcFrame.center * scale;
      _clampImage();
    } else {
      fit();
    }
    return true;
  }

  void reset() {
    quarterTurns = 0;
    aspect = CropAspect.free;
    modified = false;
    fit();
  }

  void rotate() {
    quarterTurns = (quarterTurns + 1) % 4;
    modified = true;
    fit();
  }

  void selectAspect(CropAspect next) {
    if (lockedRatio != null || next == aspect) return;
    aspect = next;
    modified = true;
    // Going back to free keeps the current frame and only unlocks it.
    if (next != CropAspect.free) fit();
  }

  /// The largest frame with the current ratio, centred, with the photo just
  /// covering it.
  void fit() {
    if (area.isEmpty) return;
    final image = imageSize;
    final r = ratio ?? image.width / image.height;
    final width = math.min(area.width, area.height * r);
    frame = Rect.fromCenter(center: area.center, width: width, height: width / r);
    scale = minScale;
    offset = frame.center - Offset(image.width * scale / 2, image.height * scale / 2);
  }

  /// Pans the photo by [pan] after zooming it [zoom] times around [centroid].
  void transform(Offset centroid, Offset pan, double zoom) {
    final next = (scale * zoom).clamp(minScale, maxScale).toDouble();
    offset = centroid - (centroid - offset) * (next / scale) + pan;
    scale = next;
    modified = true;
    _clampImage();
  }

  /// The photo may never uncover part of the frame.
  void _clampImage() {
    final size = imageSize * scale;
    offset = Offset(
      _coerce(offset.dx, frame.right - size.width, frame.left),
      _coerce(offset.dy, frame.bottom - size.height, frame.top),
    );
  }

  /// The handle under [position], or null when the touch drags the photo.
  CropHandle? handleAt(Offset position, double touchRadius) {
    final corners = <(CropHandle, Offset)>[
      (CropHandle.topLeft, frame.topLeft),
      (CropHandle.topRight, frame.topRight),
      (CropHandle.bottomRight, frame.bottomRight),
      (CropHandle.bottomLeft, frame.bottomLeft),
    ];
    CropHandle? nearest;
    var best = touchRadius * 1.5;
    for (final (handle, corner) in corners) {
      final distance = (corner - position).distance;
      if (distance <= best) {
        best = distance;
        nearest = handle;
      }
    }
    if (nearest != null) return nearest;
    // With a ratio in effect only the corners can be dragged.
    if (ratio != null) return null;
    final withinX = position.dx >= frame.left && position.dx <= frame.right;
    final withinY = position.dy >= frame.top && position.dy <= frame.bottom;
    if (withinY && (position.dx - frame.left).abs() <= touchRadius) return CropHandle.leftEdge;
    if (withinY && (position.dx - frame.right).abs() <= touchRadius) return CropHandle.rightEdge;
    if (withinX && (position.dy - frame.top).abs() <= touchRadius) return CropHandle.topEdge;
    if (withinX && (position.dy - frame.bottom).abs() <= touchRadius) return CropHandle.bottomEdge;
    return null;
  }

  /// [handle] dragged by [delta] from the frame [start] it had when touched.
  void resize(CropHandle handle, Rect start, Offset delta) {
    // The frame has to stay on the photo and inside the area.
    final bounds = imageRect.intersect(area);
    final r = ratio;
    frame = r == null ? _resizeFree(handle, start, delta, bounds) : _resizeLocked(handle, start, delta, bounds, r);
    modified = true;
  }

  Rect _resizeFree(CropHandle handle, Rect start, Offset delta, Rect bounds) {
    // A frame already below the minimum (a very thin photo) is not forced open.
    final minWidth = math.min(minFrameSize, start.width);
    final minHeight = math.min(minFrameSize, start.height);
    var left = start.left;
    var top = start.top;
    var right = start.right;
    var bottom = start.bottom;
    if (handle.movesLeft) left = _coerce(start.left + delta.dx, bounds.left, right - minWidth);
    if (handle.movesRight) right = _coerce(start.right + delta.dx, left + minWidth, bounds.right);
    if (handle.movesTop) top = _coerce(start.top + delta.dy, bounds.top, bottom - minHeight);
    if (handle.movesBottom) bottom = _coerce(start.bottom + delta.dy, top + minHeight, bounds.bottom);
    return Rect.fromLTRB(left, top, right, bottom);
  }

  // The opposite corner stays put; whichever direction the finger pulled
  // further sets the width, and the height follows the ratio.
  Rect _resizeLocked(CropHandle handle, Rect start, Offset delta, Rect bounds, double ratio) {
    final anchorX = handle.movesLeft ? start.right : start.left;
    final anchorY = handle.movesTop ? start.bottom : start.top;
    final pointerX = (handle.movesLeft ? start.left : start.right) + delta.dx;
    final pointerY = (handle.movesTop ? start.top : start.bottom) + delta.dy;
    final wantWidth = handle.movesLeft ? anchorX - pointerX : pointerX - anchorX;
    final wantHeight = handle.movesTop ? anchorY - pointerY : pointerY - anchorY;
    final maxWidth = math.min(
      handle.movesLeft ? anchorX - bounds.left : bounds.right - anchorX,
      (handle.movesTop ? anchorY - bounds.top : bounds.bottom - anchorY) * ratio,
    );
    final minWidth = math.min(math.max(minFrameSize, minFrameSize * ratio), start.width);
    final width = _coerce(math.max(wantWidth, wantHeight * ratio), minWidth, maxWidth);
    final height = width / ratio;
    final left = handle.movesLeft ? anchorX - width : anchorX;
    final top = handle.movesTop ? anchorY - height : anchorY;
    return Rect.fromLTWH(left, top, width, height);
  }

  /// How the frame grows back into the middle after a corner drag, or null
  /// when it is already there.
  CropRefit? refit() {
    if (area.isEmpty || frame.isEmpty) return null;
    final factor = math.max(
      1.0,
      math.min(math.min(area.width / frame.width, area.height / frame.height), maxScale / scale),
    );
    final topLeft = area.center - Offset(frame.width * factor / 2, frame.height * factor / 2);
    if ((factor - 1).abs() < 1e-3 && (topLeft - frame.topLeft).distance < 0.5) return null;
    return CropRefit(frame: frame, offset: offset, scale: scale, factor: factor, topLeft: topLeft);
  }

  /// Moves frame and photo [t] of the way through [plan]. Both follow the
  /// same similarity transform, so the photo keeps covering the frame and
  /// the cropped region never changes along the way.
  void applyRefit(CropRefit plan, double t) {
    final k = ui.lerpDouble(1, plan.factor, t)!;
    final topLeft = Offset.lerp(plan.frame.topLeft, plan.topLeft, t)!;
    frame = topLeft & (plan.frame.size * k);
    offset = topLeft + (plan.offset - plan.frame.topLeft) * k;
    scale = plan.scale * k;
  }

  /// The framed part of the turned photo, in whole source pixels.
  Rect cropRect() {
    final image = imageSize;
    final raw = Rect.fromLTRB(
      (frame.left - offset.dx) / scale,
      (frame.top - offset.dy) / scale,
      (frame.right - offset.dx) / scale,
      (frame.bottom - offset.dy) / scale,
    ).intersect(Offset.zero & image);
    final width = image.width.round();
    final height = image.height.round();
    final left = raw.left.round().clamp(0, width - 1);
    final top = raw.top.round().clamp(0, height - 1);
    final right = raw.right.round().clamp(left + 1, width);
    final bottom = raw.bottom.round().clamp(top + 1, height);
    return Rect.fromLTRB(left.toDouble(), top.toDouble(), right.toDouble(), bottom.toDouble());
  }
}

/// Clamp that settles in the middle when the bounds cross, which floating
/// point error or a frame below the minimum size can cause.
double _coerce(double value, double min, double max) => min > max ? (min + max) / 2 : value.clamp(min, max).toDouble();

/// Draws [image] turned clockwise by [quarterTurns] with its new top-left
/// corner at the origin, one canvas unit per source pixel.
void _paintTurned(Canvas canvas, ui.Image image, int quarterTurns, FilterQuality quality) {
  final width = image.width.toDouble();
  final height = image.height.toDouble();
  final turned = quarterTurns.isOdd ? Size(height, width) : Size(width, height);
  canvas.save();
  canvas.translate(turned.width / 2, turned.height / 2);
  canvas.rotate(quarterTurns * math.pi / 2);
  canvas.translate(-width / 2, -height / 2);
  canvas.drawImage(image, Offset.zero, Paint()..filterQuality = quality);
  canvas.restore();
}

String _dataUriExt(String uri) {
  final comma = uri.indexOf(',');
  if (!uri.startsWith('data:') || comma < 5) return 'png';
  final mime = uri.substring(5, comma).split(';').first.trim().toLowerCase();
  return MediaEncoder.extFromMime(mime);
}

/// Lets a picked or captured photo be cropped before it enters the composer.
///
/// Preserves full single-image compatibility (pops `String?`) while sharing the
/// unified editor engine with [ImageBatchEditorPage].
class ImageEditorPage extends StatelessWidget {
  const ImageEditorPage({super.key, required this.imageUrl});

  /// Convenience factory for editing multiple photos in one unified batch flow.
  static ImageBatchEditorPage batch({Key? key, required List<String> imageUrls, int initialIndex = 0}) =>
      ImageBatchEditorPage(key: key, imageUrls: imageUrls, initialIndex: initialIndex);

  final String imageUrl;

  @override
  Widget build(BuildContext context) {
    return _ImageEditorWorkspace(imageUrls: [imageUrl], singleMode: true);
  }
}

/// Multi-image batch crop & rotate workspace.
///
/// Imports all selected photos into a single editor with an ordered filmstrip,
/// independent non-destructive per-image edit states, reordering/removal, and
/// lossless passthrough for untouched images. Pops `List<String>?` in order.
class ImageBatchEditorPage extends StatelessWidget {
  const ImageBatchEditorPage({super.key, required this.imageUrls, this.initialIndex = 0});

  final List<String> imageUrls;
  final int initialIndex;

  @override
  Widget build(BuildContext context) {
    return _ImageEditorWorkspace(imageUrls: imageUrls, initialIndex: initialIndex, singleMode: false);
  }
}

/// Per-photo state held inside [_ImageEditorWorkspace].
class _BatchPhotoItem {
  _BatchPhotoItem({required this.id, required this.url})
    : thumbnailProvider = ResizeImage.resizeIfNeeded(160, null, imageProviderFor(url));

  final int id;
  final String url;
  final ImageProvider thumbnailProvider;

  Uint8List? rawBytes;
  ui.Image? image;
  CropGeometry? crop;
  bool loading = false;
  String? error;
  int lastUsedTick = 0;

  bool get isLoaded => image != null && crop != null;
  bool get isEdited => crop?.hasEffectiveEdit ?? false;
  bool get canReset => crop?.modified ?? false;
}

class _ImageEditorWorkspace extends StatefulWidget {
  const _ImageEditorWorkspace({required this.imageUrls, this.initialIndex = 0, required this.singleMode});

  final List<String> imageUrls;
  final int initialIndex;
  final bool singleMode;

  @override
  State<_ImageEditorWorkspace> createState() => _ImageEditorWorkspaceState();
}

class _ImageEditorWorkspaceState extends State<_ImageEditorWorkspace> with SingleTickerProviderStateMixin {
  late final List<_BatchPhotoItem> _items;
  final List<ui.Image> _retiredImages = [];
  final ScrollController _filmstripScroll = ScrollController();

  int _activeIndex = 0;
  int _useClock = 0;
  bool _saving = false;
  bool _disposed = false;

  /// Thirds are drawn while a finger is down.
  bool _interacting = false;

  /// Fingers on the canvas, in canvas coordinates. Raw pointers instead of a
  /// scale recognizer: like RikkaHub, the frame and photo follow from the very
  /// first move, with no slop before a corner starts moving.
  final Map<int, Offset> _touches = {};

  /// A corner or edge being dragged by one finger.
  CropHandle? _handle;
  int? _handlePointer;
  Offset _handleOrigin = Offset.zero;
  Rect _dragFrame = Rect.zero;

  /// Set once a corner drag ends with other fingers still down; those are
  /// ignored until every finger is up, so they cannot nudge the photo.
  bool _waitForRelease = false;

  late final AnimationController _refit = AnimationController(vsync: this, duration: const Duration(milliseconds: 360))
    ..addListener(_tickRefit);
  CropRefit? _refitPlan;
  CropGeometry? _refitTarget;

  _BatchPhotoItem? get _activeItem => _items.isEmpty ? null : _items[_activeIndex.clamp(0, _items.length - 1)];

  int get _editedCount => _items.where((item) => item.isEdited).length;

  @override
  void initState() {
    super.initState();
    _items = [for (var i = 0; i < widget.imageUrls.length; i++) _BatchPhotoItem(id: i, url: widget.imageUrls[i])];
    if (_items.isNotEmpty) {
      _activeIndex = widget.initialIndex.clamp(0, _items.length - 1);
      unawaited(_activateAndPrefetch(_activeIndex));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _refit.dispose();
    _filmstripScroll.dispose();
    for (final item in _items) {
      item.image?.dispose();
      item.image = null;
    }
    for (final img in _retiredImages) {
      img.dispose();
    }
    _retiredImages.clear();
    super.dispose();
  }

  void _retireImage(ui.Image? image) {
    if (image == null) return;
    _retiredImages.add(image);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || _retiredImages.isEmpty) return;
      for (final img in _retiredImages) {
        img.dispose();
      }
      _retiredImages.clear();
    });
  }

  Future<void> _activateAndPrefetch(int index) async {
    if (index < 0 || index >= _items.length) return;
    final active = _items[index];
    await _ensureLoaded(active);
    if (!mounted || _disposed) return;
    // Gently warm immediate neighbors so sequential stepping feels instant.
    final neighbors = <int>[if (index + 1 < _items.length) index + 1, if (index - 1 >= 0) index - 1];
    for (final neighborIndex in neighbors) {
      if (!mounted || _disposed) return;
      if (neighborIndex >= 0 && neighborIndex < _items.length) {
        final neighbor = _items[neighborIndex];
        if (neighbor.image == null && !neighbor.loading && neighbor.error == null) {
          unawaited(_ensureLoaded(neighbor));
        }
      }
    }
  }

  Future<Uint8List> _readRawBytes(_BatchPhotoItem item) async {
    final cached = item.rawBytes;
    if (cached != null) return cached;
    final bytes = item.url.startsWith('data:')
        ? MediaEncoder.decodeDataUri(item.url)
        : await File(AppPaths.resolve(item.url)).readAsBytes();
    if (bytes == null) throw StateError(t('无法读取图片', 'Unable to load image'));
    item.rawBytes = bytes;
    return bytes;
  }

  Future<ui.Image?> _ensureLoaded(_BatchPhotoItem item) async {
    item.lastUsedTick = ++_useClock;
    if (item.image != null) {
      item.crop ??= CropGeometry(sourceSize: Size(item.image!.width.toDouble(), item.image!.height.toDouble()));
      return item.image;
    }
    if (item.loading) return null;

    item.loading = true;
    item.error = null;
    if (mounted) setState(() {});

    ui.Image? decoded;
    try {
      final bytes = await _readRawBytes(item);
      // Huge camera photos are scaled down on decode, like RikkaHub; giving
      // only the width keeps the aspect ratio whatever the EXIF orientation.
      final codec = await ui.instantiateImageCodecWithSize(
        await ui.ImmutableBuffer.fromUint8List(bytes),
        getTargetSize: (width, height) {
          final longest = math.max(width, height);
          if (longest <= _maxImageSize) return const ui.TargetImageSize();
          return ui.TargetImageSize(width: math.max(1, (width * _maxImageSize / longest).round()));
        },
      );
      try {
        decoded = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      if (_disposed || !_items.contains(item)) return null;
      final image = decoded;
      decoded = null; // Owned by item until retired or disposed.
      item.image = image;
      item.crop ??= CropGeometry(sourceSize: Size(image.width.toDouble(), image.height.toDouble()));
      item.loading = false;
      item.error = null;
      item.lastUsedTick = ++_useClock;
      _evictExcessDecodedImages(keep: item);
      if (mounted) setState(() {});
      return image;
    } catch (error) {
      item.loading = false;
      item.error = '$error';
      if (mounted) setState(() {});
      return null;
    } finally {
      decoded?.dispose();
    }
  }

  void _evictExcessDecodedImages({required _BatchPhotoItem keep}) {
    final active = _activeItem;
    final loaded = _items.where((it) => it.image != null && it != keep && it != active).toList();
    final totalLoaded =
        loaded.length +
        (keep.image != null ? 1 : 0) +
        (active != null && active != keep && active.image != null ? 1 : 0);
    if (totalLoaded <= _maxCachedDecodedImages) return;
    loaded.sort((a, b) => a.lastUsedTick.compareTo(b.lastUsedTick));
    var toEvict = totalLoaded - _maxCachedDecodedImages;
    for (final candidate in loaded) {
      if (toEvict <= 0) break;
      final img = candidate.image;
      candidate.image = null;
      _retireImage(img);
      toEvict--;
    }
  }

  // ---------------------------------------------------------------- gestures

  void _clearGestureState() {
    _touches.clear();
    _handle = null;
    _handlePointer = null;
    _waitForRelease = false;
    _interacting = false;
  }

  void _pointerDown(PointerDownEvent event) {
    final crop = _activeItem?.crop;
    if (crop == null || !crop.isReady || _saving) return;
    // A press stops a spring-back that is still running, right where it is.
    _stopRefit();
    _touches[event.pointer] = event.localPosition;
    if (_touches.length == 1) {
      _waitForRelease = false;
      final handle = crop.handleAt(event.localPosition, _touchRadius);
      if (handle != null) {
        _handle = handle;
        _handlePointer = event.pointer;
        _handleOrigin = event.localPosition;
        _dragFrame = crop.frame;
      }
    }
    if (!_interacting) setState(() => _interacting = true);
  }

  void _pointerMove(PointerMoveEvent event) {
    final crop = _activeItem?.crop;
    if (crop == null || !_touches.containsKey(event.pointer)) return;
    final handle = _handle;
    if (handle != null || _waitForRelease) {
      _touches[event.pointer] = event.localPosition;
      if (handle != null && event.pointer == _handlePointer) {
        setState(() => crop.resize(handle, _dragFrame, event.localPosition - _handleOrigin));
      }
      return;
    }
    // Zoom around where the fingers were, then follow them: the same centroid,
    // zoom and pan RikkaHub derives from every pointer event.
    final before = _touches.values.toList();
    _touches[event.pointer] = event.localPosition;
    final after = _touches.values.toList();
    final from = _centroid(before);
    final to = _centroid(after);
    final spanBefore = _span(before, from);
    final zoom = after.length > 1 && spanBefore > 0 ? _span(after, to) / spanBefore : 1.0;
    if (zoom == 1 && to == from) return;
    setState(() => crop.transform(from, to - from, zoom));
  }

  void _pointerGone(PointerEvent event) {
    if (_touches.remove(event.pointer) == null) return;
    if (event.pointer == _handlePointer) {
      _handle = null;
      _handlePointer = null;
      _waitForRelease = _touches.isNotEmpty;
      _startRefit();
    }
    if (_touches.isEmpty) {
      _waitForRelease = false;
      if (_interacting) setState(() => _interacting = false);
    }
  }

  static Offset _centroid(List<Offset> points) =>
      points.fold(Offset.zero, (sum, p) => sum + p) / points.length.toDouble();

  static double _span(List<Offset> points, Offset centroid) =>
      points.fold(0.0, (sum, p) => sum + (p - centroid).distance) / points.length;

  void _startRefit() {
    final crop = _activeItem?.crop;
    final plan = crop?.refit();
    if (plan == null || crop == null) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      setState(() => crop.applyRefit(plan, 1));
      return;
    }
    _refitPlan = plan;
    _refitTarget = crop;
    unawaited(_refit.forward(from: 0));
  }

  void _tickRefit() {
    final plan = _refitPlan;
    final crop = _refitTarget;
    if (plan == null || crop == null) return;
    setState(() => crop.applyRefit(plan, Curves.easeOutCubic.transform(_refit.value)));
  }

  /// Snaps an in-flight spring-back to completion so switching or exporting
  /// always preserves the user's settled crop region.
  void _finishRefit() {
    final plan = _refitPlan;
    final crop = _refitTarget;
    _refit.stop();
    _refitPlan = null;
    _refitTarget = null;
    if (plan != null && crop != null) {
      crop.applyRefit(plan, 1);
    }
  }

  void _stopRefit() {
    _refit.stop();
    _refitPlan = null;
    _refitTarget = null;
  }

  // ----------------------------------------------------------------- actions

  void _edit(void Function(CropGeometry crop) change) {
    final crop = _activeItem?.crop;
    if (crop == null || _saving) return;
    _stopRefit();
    // The frame is about to be laid out again; a corner still under a finger
    // must not keep resizing from where it was.
    _handle = null;
    _handlePointer = null;
    _waitForRelease = _touches.isNotEmpty;
    setState(() => change(crop));
  }

  void _selectIndex(int index) {
    if (_saving || index < 0 || index >= _items.length || index == _activeIndex) return;
    _finishRefit();
    _clearGestureState();
    setState(() => _activeIndex = index);
    unawaited(_activateAndPrefetch(index));
    _scrollFilmstripTo(index);
  }

  void _moveActiveBy(int delta) {
    if (_saving || _items.length <= 1) return;
    final next = _activeIndex + delta;
    if (next < 0 || next >= _items.length) return;
    _finishRefit();
    _clearGestureState();
    setState(() {
      final moved = _items.removeAt(_activeIndex);
      _items.insert(next, moved);
      _activeIndex = next;
    });
    _scrollFilmstripTo(next);
  }

  void _removeAt(int index) {
    if (_saving || _items.length <= 1 || index < 0 || index >= _items.length) return;
    _finishRefit();
    _clearGestureState();
    final removed = _items.removeAt(index);
    _retireImage(removed.image);
    removed.image = null;
    final nextIndex = index < _activeIndex ? _activeIndex - 1 : _activeIndex.clamp(0, _items.length - 1);
    setState(() => _activeIndex = nextIndex);
    unawaited(_activateAndPrefetch(nextIndex));
    _scrollFilmstripTo(nextIndex);
  }

  void _scrollFilmstripTo(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_filmstripScroll.hasClients) return;
      final position = _filmstripScroll.position;
      if (position.maxScrollExtent <= 0) return;
      const itemPitch = 68.0; // 60px tile slot + 8px gap
      final target = (index * itemPitch + 30.0 - position.viewportDimension / 2).clamp(0.0, position.maxScrollExtent);
      if (MewMotion.reduceMotion(context)) {
        _filmstripScroll.jumpTo(target);
      } else {
        unawaited(_filmstripScroll.animateTo(target, duration: MewMotion.standard, curve: MewMotion.decelerate));
      }
    });
  }

  Future<String> _renderEditedItem(_BatchPhotoItem item, CropGeometry crop) async {
    final image = item.image ?? await _ensureLoaded(item);
    if (image == null) throw StateError(t('无法读取图片', 'Unable to load image'));
    final region = crop.cropRect();
    final downscale = math.min(1.0, _maxImageSize / math.max(region.width, region.height));
    final width = math.max(1, (region.width * downscale).round());
    final height = math.max(1, (region.height * downscale).round());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));
    canvas.scale(width / region.width, height / region.height);
    canvas.translate(-region.left, -region.top);
    _paintTurned(canvas, image, crop.quarterTurns, FilterQuality.high);
    final picture = recorder.endRecording();
    final ui.Image output;
    try {
      output = await picture.toImage(width, height);
    } finally {
      picture.dispose();
    }
    final ByteData? data;
    try {
      data = await output.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      output.dispose();
    }
    if (data == null) throw StateError(t('无法裁剪图片', 'Unable to crop the photo'));
    return Attachments.storeBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), 'png');
  }

  Future<void> _confirm() async {
    if (_saving || _items.isEmpty) return;
    final active = _activeItem;
    if (active == null) return;
    if (widget.singleMode && (active.image == null || active.crop == null || !active.crop!.isReady)) {
      return;
    }
    if (active.loading) return;

    _finishRefit();
    setState(() => _saving = true);

    final newlyStored = <String>[];
    final results = <String>[];
    try {
      for (final item in _items) {
        final crop = item.crop;
        if (crop != null && crop.hasEffectiveEdit) {
          final stored = await _renderEditedItem(item, crop);
          newlyStored.add(stored);
          results.add(stored);
        } else if (widget.singleMode && item.url.startsWith('data:')) {
          // Single-image callers (including existing tests) expect a stored file
          // path on disk; store the raw decoded bytes losslessly without re-encoding.
          final rawBytes = await _readRawBytes(item);
          final stored = await Attachments.storeBytes(rawBytes, _dataUriExt(item.url));
          newlyStored.add(stored);
          results.add(stored);
        } else {
          // Lossless fast-path: keep the original file or data URL untouched.
          results.add(item.url);
        }
      }
      if (mounted) {
        setState(() => _saving = false);
        Navigator.of(context).pop(widget.singleMode ? results.first : results);
      } else {
        for (final stored in newlyStored) {
          await Attachments.deleteStored(stored);
        }
      }
    } catch (error) {
      for (final stored in newlyStored) {
        await Attachments.deleteStored(stored);
      }
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  // -------------------------------------------------------------------- view

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final active = _activeItem;
    final crop = active?.crop;
    final dark = theme.brightness == Brightness.dark;
    final isBatch = !widget.singleMode && _items.length > 1;
    final canConfirm =
        active != null &&
        !active.loading &&
        (widget.singleMode ? (active.image != null && crop != null) : active.error == null);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: mewSystemUiOverlayStyle(dark ? Brightness.dark : Brightness.light),
      child: PopScope(
        canPop: !_saving,
        child: Scaffold(
          backgroundColor: scheme.surfaceContainer,
          body: SafeArea(
            child: AbsorbPointer(
              absorbing: _saving,
              child: Column(
                children: [
                  _CropTopBar(
                    ready: active != null && active.isLoaded,
                    canConfirm: canConfirm,
                    canReset: active?.canReset ?? false,
                    saving: _saving,
                    currentIndex: _activeIndex,
                    totalCount: _items.length,
                    isBatch: isBatch,
                    onClose: () => Navigator.of(context).maybePop(),
                    onRotate: () => _edit((c) => c.rotate()),
                    onReset: () => _edit((c) => c.reset()),
                    onPrev: () => _selectIndex(_activeIndex - 1),
                    onNext: () => _selectIndex(_activeIndex + 1),
                    onConfirm: _confirm,
                  ),
                  Expanded(child: _body(scheme, active)),
                  AnimatedSize(
                    duration: MewMotion.duration(context, MewMotion.standard),
                    curve: MewMotion.decelerate,
                    alignment: Alignment.bottomCenter,
                    child: isBatch
                        ? _BatchFilmstripDock(
                            items: _items,
                            activeIndex: _activeIndex,
                            editedCount: _editedCount,
                            saving: _saving,
                            scrollController: _filmstripScroll,
                            onSelect: _selectIndex,
                            onRemove: _removeAt,
                            onMoveLeft: () => _moveActiveBy(-1),
                            onMoveRight: () => _moveActiveBy(1),
                          )
                        : const SizedBox(width: double.infinity),
                  ),
                  if (crop != null && crop.lockedRatio == null)
                    _CropAspectBar(selected: crop.aspect, onSelect: (a) => _edit((c) => c.selectAspect(a))),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(ColorScheme scheme, _BatchPhotoItem? item) {
    if (item == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.photo_library_outlined, size: 42, color: scheme.onSurfaceVariant),
              const SizedBox(height: 12),
              Text(t('没有可编辑的图片', 'No images to edit'), textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(onPressed: () => Navigator.of(context).maybePop(), child: Text(t('返回', 'Back'))),
            ],
          ),
        ),
      );
    }
    final image = item.image;
    final crop = item.crop;
    if (item.loading || (image == null && item.error == null)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (image == null || crop == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.broken_image_outlined, size: 42, color: scheme.onSurfaceVariant),
              const SizedBox(height: 12),
              Text(item.error ?? t('无法读取图片', 'Unable to load image'), textAlign: TextAlign.center),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (_items.length > 1)
                    OutlinedButton.icon(
                      onPressed: () => _removeAt(_activeIndex),
                      icon: const Icon(Icons.delete_outline_rounded, size: 18),
                      label: Text(t('移除此图', 'Remove photo')),
                    ),
                  FilledButton(onPressed: () => Navigator.of(context).maybePop(), child: Text(t('返回', 'Back'))),
                ],
              ),
            ],
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final size = box.biggest;
        final area = Rect.fromLTRB(
          _framePadding.left,
          _framePadding.top,
          math.max(_framePadding.left + 1, size.width - _framePadding.right),
          math.max(_framePadding.top + 1, size.height - _framePadding.bottom),
        );
        // A new canvas size updates layout; a running spring-back would fight it.
        if (crop.layout(area)) _stopRefit();
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _pointerDown,
          onPointerMove: _pointerMove,
          onPointerUp: _pointerGone,
          onPointerCancel: _pointerGone,
          // Zoomed in, the photo would otherwise draw over both bars.
          child: ClipRect(
            child: CustomPaint(
              key: const ValueKey('image-editor-canvas'),
              size: size,
              painter: _CropPainter(image: image, crop: crop, interacting: _interacting),
            ),
          ),
        );
      },
    );
  }
}

/// Top bar: single-image clean chrome (Close / Rotate + Reset / Check) or
/// batch chrome (Close / Index Stepper + Action Cluster / Done (N) pill).
class _CropTopBar extends StatelessWidget {
  const _CropTopBar({
    required this.ready,
    required this.canConfirm,
    required this.canReset,
    required this.saving,
    required this.currentIndex,
    required this.totalCount,
    required this.isBatch,
    required this.onClose,
    required this.onRotate,
    required this.onReset,
    required this.onPrev,
    required this.onNext,
    required this.onConfirm,
  });

  final bool ready;
  final bool canConfirm;
  final bool canReset;
  final bool saving;
  final int currentIndex;
  final int totalCount;
  final bool isBatch;
  final VoidCallback onClose;
  final VoidCallback onRotate;
  final VoidCallback onReset;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (!isBatch) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            IconButton(
              key: const ValueKey('image-editor-close'),
              tooltip: t('取消', 'Cancel'),
              onPressed: saving ? null : onClose,
              icon: const Icon(Icons.close_rounded),
            ),
            const Spacer(),
            IconButton(
              key: const ValueKey('image-editor-rotate'),
              tooltip: t('旋转', 'Rotate'),
              onPressed: ready && !saving ? onRotate : null,
              icon: const Icon(Icons.rotate_90_degrees_cw_outlined),
            ),
            IconButton(
              key: const ValueKey('image-editor-reset'),
              tooltip: t('重置', 'Reset'),
              onPressed: canReset && !saving ? onReset : null,
              icon: const Icon(Icons.sync_rounded),
            ),
            const Spacer(),
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: IconButton.filled(
                key: const ValueKey('image-editor-confirm'),
                tooltip: t('完成', 'Done'),
                onPressed: canConfirm && !saving ? onConfirm : null,
                style: IconButton.styleFrom(
                  backgroundColor: scheme.primary,
                  foregroundColor: scheme.onPrimary,
                  disabledBackgroundColor: scheme.primary.withValues(alpha: saving ? 0.75 : 0.38),
                  minimumSize: const Size(44, 44),
                ),
                icon: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  child: saving
                      ? SizedBox.square(
                          key: const ValueKey('saving'),
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.2, color: scheme.onPrimary),
                        )
                      : Icon(Icons.check_rounded, key: const ValueKey('check'), color: scheme.onPrimary),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 10, 4),
      child: LayoutBuilder(
        builder: (context, box) {
          final compact = box.maxWidth < 380;
          return Row(
            children: [
              IconButton(
                key: const ValueKey('image-editor-close'),
                tooltip: t('取消', 'Cancel'),
                onPressed: saving ? null : onClose,
                visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
                icon: const Icon(Icons.close_rounded),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _IndexStepperPill(
                          currentIndex: currentIndex,
                          totalCount: totalCount,
                          enabled: !saving,
                          compact: compact,
                          onPrev: onPrev,
                          onNext: onNext,
                        ),
                        SizedBox(width: compact ? 6 : 8),
                        _TopActionCluster(
                          ready: ready,
                          canReset: canReset,
                          saving: saving,
                          compact: compact,
                          onRotate: onRotate,
                          onReset: onReset,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _BatchConfirmPill(
                count: totalCount,
                enabled: canConfirm && !saving,
                saving: saving,
                compact: compact,
                onConfirm: onConfirm,
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Refined `‹ 1 / N ›` stepper pill in the batch editor top bar.
class _IndexStepperPill extends StatelessWidget {
  const _IndexStepperPill({
    required this.currentIndex,
    required this.totalCount,
    required this.enabled,
    required this.compact,
    required this.onPrev,
    required this.onNext,
  });

  final int currentIndex;
  final int totalCount;
  final bool enabled;
  final bool compact;
  final VoidCallback onPrev;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final canPrev = enabled && currentIndex > 0;
    final canNext = enabled && currentIndex < totalCount - 1;
    final height = compact ? 34.0 : 36.0;
    final btnWidth = compact ? 28.0 : 32.0;

    return Container(
      height: height,
      decoration: BoxDecoration(
        color: mew.elevatedSurface,
        borderRadius: MewRadius.rPill,
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.92), width: 0.9),
        boxShadow: MewShadows.soft(context),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: t('上一张', 'Previous photo'),
            child: Pressable(
              key: const ValueKey('batch-editor-prev'),
              onTap: canPrev ? onPrev : null,
              scale: 0.88,
              child: SizedBox(
                width: btnWidth,
                height: height,
                child: Icon(
                  Icons.chevron_left_rounded,
                  size: compact ? 18 : 19,
                  color: canPrev ? scheme.onSurface : scheme.onSurfaceVariant.withValues(alpha: 0.3),
                ),
              ),
            ),
          ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: compact ? 2 : 4),
            child: Text(
              '${currentIndex + 1} / $totalCount',
              key: const ValueKey('batch-editor-counter'),
              style: theme.textTheme.labelLarge?.copyWith(
                fontSize: compact ? 12.5 : 13,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Tooltip(
            message: t('下一张', 'Next photo'),
            child: Pressable(
              key: const ValueKey('batch-editor-next'),
              onTap: canNext ? onNext : null,
              scale: 0.88,
              child: SizedBox(
                width: btnWidth,
                height: height,
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: compact ? 18 : 19,
                  color: canNext ? scheme.onSurface : scheme.onSurfaceVariant.withValues(alpha: 0.3),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Rotate + Reset icon cluster seated cleanly beside the index pill.
class _TopActionCluster extends StatelessWidget {
  const _TopActionCluster({
    required this.ready,
    required this.canReset,
    required this.saving,
    required this.compact,
    required this.onRotate,
    required this.onReset,
  });

  final bool ready;
  final bool canReset;
  final bool saving;
  final bool compact;
  final VoidCallback onRotate;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final height = compact ? 34.0 : 36.0;
    final btnWidth = compact ? 34.0 : 38.0;

    return Container(
      height: height,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.78),
        borderRadius: MewRadius.rPill,
        border: Border.all(color: mew.subtleBorder, width: 0.75),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            key: const ValueKey('image-editor-rotate'),
            tooltip: t('旋转', 'Rotate'),
            onPressed: ready && !saving ? onRotate : null,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints.tightFor(width: btnWidth, height: height),
            iconSize: compact ? 19 : 20,
            icon: const Icon(Icons.rotate_90_degrees_cw_outlined),
          ),
          IconButton(
            key: const ValueKey('image-editor-reset'),
            tooltip: t('重置', 'Reset'),
            onPressed: canReset && !saving ? onReset : null,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints.tightFor(width: btnWidth, height: height),
            iconSize: compact ? 19 : 20,
            icon: const Icon(Icons.sync_rounded),
          ),
        ],
      ),
    );
  }
}

/// Primary confirm pill for multi-image batch export: `✓ 完成 (N)` / `Done (N)`.
class _BatchConfirmPill extends StatelessWidget {
  const _BatchConfirmPill({
    required this.count,
    required this.enabled,
    required this.saving,
    required this.compact,
    required this.onConfirm,
  });

  final int count;
  final bool enabled;
  final bool saving;
  final bool compact;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final height = compact ? 38.0 : 40.0;
    final activeColor = saving
        ? scheme.primary.withValues(alpha: 0.78)
        : enabled
        ? scheme.primary
        : scheme.primary.withValues(alpha: 0.38);

    return Semantics(
      button: true,
      enabled: enabled,
      label: t('完成并导入 $count 张图片', 'Done, import $count photos'),
      child: Pressable(
        key: const ValueKey('image-editor-confirm'),
        onTap: enabled ? onConfirm : null,
        scale: 0.94,
        child: AnimatedContainer(
          duration: MewMotion.duration(context, MewMotion.fast),
          curve: MewMotion.decelerate,
          height: height,
          padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 14),
          decoration: BoxDecoration(
            color: activeColor,
            borderRadius: MewRadius.rPill,
            boxShadow: enabled && !saving
                ? [BoxShadow(color: scheme.primary.withValues(alpha: 0.28), blurRadius: 10, offset: const Offset(0, 3))]
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: saving
                    ? SizedBox.square(
                        key: const ValueKey('saving'),
                        dimension: 15,
                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                      )
                    : Icon(
                        Icons.check_rounded,
                        key: const ValueKey('check'),
                        size: compact ? 17 : 18,
                        color: scheme.onPrimary,
                      ),
              ),
              const SizedBox(width: 5),
              Text(
                saving ? t('处理中…', 'Saving…') : t('完成 ($count)', 'Done ($count)'),
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.labelLarge?.copyWith(
                  fontSize: compact ? 12.5 : 13.5,
                  fontWeight: FontWeight.w700,
                  color: scheme.onPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Ordered multi-image filmstrip dock seated between the crop canvas and the
/// aspect ratio bar. Displays sequence numbers, live cropped/rotated previews,
/// edited badges, quick reordering, and active-image removal.
class _BatchFilmstripDock extends StatelessWidget {
  const _BatchFilmstripDock({
    required this.items,
    required this.activeIndex,
    required this.editedCount,
    required this.saving,
    required this.scrollController,
    required this.onSelect,
    required this.onRemove,
    required this.onMoveLeft,
    required this.onMoveRight,
  });

  final List<_BatchPhotoItem> items;
  final int activeIndex;
  final int editedCount;
  final bool saving;
  final ScrollController scrollController;
  final ValueChanged<int> onSelect;
  final ValueChanged<int> onRemove;
  final VoidCallback onMoveLeft;
  final VoidCallback onMoveRight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final tt = theme.textTheme;
    final total = items.length;

    return Container(
      key: const ValueKey('batch-editor-filmstrip'),
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 2),
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      decoration: BoxDecoration(
        color: mew.elevatedSurface.withValues(alpha: dark ? 0.94 : 0.96),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.92), width: 0.9),
        boxShadow: MewShadows.soft(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 0, 2, 5),
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Icon(Icons.collections_outlined, size: 14, color: scheme.primary),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          t('第 ${activeIndex + 1} 张 · 按顺序编辑', 'Photo ${activeIndex + 1} · Edit in order'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: tt.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      if (editedCount > 0) ...[
                        const SizedBox(width: 6),
                        Container(
                          key: const ValueKey('batch-editor-edited-summary'),
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: mew.accentSoft,
                            borderRadius: MewRadius.rPill,
                            border: Border.all(color: scheme.primary.withValues(alpha: 0.25), width: 0.75),
                          ),
                          child: Text(
                            t('已编辑 $editedCount/$total', '$editedCount/$total edited'),
                            maxLines: 1,
                            softWrap: false,
                            style: tt.labelSmall?.copyWith(
                              fontSize: 10.5,
                              color: scheme.primary,
                              fontWeight: FontWeight.w700,
                              height: 1.1,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                _OrderActionButton(
                  key: const ValueKey('batch-editor-move-left'),
                  icon: Icons.arrow_back_rounded,
                  tooltip: t('前移一位', 'Move earlier'),
                  enabled: !saving && activeIndex > 0,
                  onTap: onMoveLeft,
                ),
                const SizedBox(width: 4),
                _OrderActionButton(
                  key: const ValueKey('batch-editor-move-right'),
                  icon: Icons.arrow_forward_rounded,
                  tooltip: t('后移一位', 'Move later'),
                  enabled: !saving && activeIndex < total - 1,
                  onTap: onMoveRight,
                ),
              ],
            ),
          ),
          SizedBox(
            height: 66,
            child: LayoutBuilder(
              builder: (context, box) {
                const tileSlotWidth = 60.0;
                const gap = 8.0;
                final totalWidth = total * tileSlotWidth + math.max(0, total - 1) * gap;
                final sidePad = totalWidth + 8 < box.maxWidth ? (box.maxWidth - totalWidth) / 2 : 4.0;
                return ListView.separated(
                  controller: scrollController,
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.fromLTRB(sidePad, 6, sidePad, 2),
                  itemCount: total,
                  separatorBuilder: (context, i) => const SizedBox(width: gap),
                  itemBuilder: (context, i) => _BatchThumbnailTile(
                    key: ValueKey('batch-editor-thumb-$i'),
                    item: items[i],
                    index: i,
                    active: i == activeIndex,
                    canRemove: !saving && total > 1,
                    onSelect: () => onSelect(i),
                    onRemove: () => onRemove(i),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _OrderActionButton extends StatelessWidget {
  const _OrderActionButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: tooltip,
        child: Pressable(
          onTap: enabled ? onTap : null,
          scale: 0.88,
          child: Container(
            width: 26,
            height: 24,
            decoration: BoxDecoration(
              color: enabled ? scheme.surfaceContainerHigh : scheme.surfaceContainerHigh.withValues(alpha: 0.45),
              borderRadius: MewRadius.rPill,
              border: Border.all(color: mew.subtleBorder, width: 0.7),
            ),
            child: Icon(
              icon,
              size: 14,
              color: enabled ? scheme.onSurface : scheme.onSurfaceVariant.withValues(alpha: 0.32),
            ),
          ),
        ),
      ),
    );
  }
}

class _BatchThumbnailTile extends StatelessWidget {
  const _BatchThumbnailTile({
    super.key,
    required this.item,
    required this.index,
    required this.active,
    required this.canRemove,
    required this.onSelect,
    required this.onRemove,
  });

  final _BatchPhotoItem item;
  final int index;
  final bool active;
  final bool canRemove;
  final VoidCallback onSelect;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final image = item.image;
    final crop = item.crop;
    final hasLivePreview = image != null && crop != null && crop.isReady;

    final Widget thumbMedia;
    if (item.error != null) {
      thumbMedia = Container(
        color: scheme.surfaceContainerHigh,
        alignment: Alignment.center,
        child: Icon(Icons.broken_image_outlined, size: 20, color: scheme.onSurfaceVariant),
      );
    } else if (hasLivePreview) {
      thumbMedia = CustomPaint(
        painter: _ThumbnailCropPainter(image: image, crop: crop),
        child: const SizedBox.expand(),
      );
    } else {
      thumbMedia = Image(
        image: item.thumbnailProvider,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (context, error, stack) => Container(
          color: scheme.surfaceContainerHigh,
          alignment: Alignment.center,
          child: Icon(Icons.broken_image_outlined, size: 20, color: scheme.onSurfaceVariant),
        ),
      );
    }

    return Semantics(
      button: true,
      selected: active,
      label: t(
        '第 ${index + 1} 张图片${item.isEdited ? '，已编辑' : ''}',
        'Photo ${index + 1}${item.isEdited ? ', edited' : ''}',
      ),
      child: SizedBox(
        width: 60,
        height: 58,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            Pressable(
              onTap: onSelect,
              scale: 0.92,
              child: AnimatedScale(
                scale: active ? 1.0 : 0.92,
                duration: MewMotion.duration(context, MewMotion.fast),
                curve: MewMotion.decelerate,
                child: AnimatedContainer(
                  duration: MewMotion.duration(context, MewMotion.fast),
                  curve: MewMotion.decelerate,
                  width: 56,
                  height: 56,
                  padding: EdgeInsets.all(active ? 2 : 0),
                  decoration: BoxDecoration(
                    color: mew.elevatedSurface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: active ? scheme.primary : mew.cardBorder.withValues(alpha: 0.92),
                      width: active ? 2.2 : 1.0,
                    ),
                    boxShadow: active
                        ? [
                            BoxShadow(
                              color: scheme.primary.withValues(alpha: dark ? 0.34 : 0.24),
                              blurRadius: 10,
                              offset: const Offset(0, 3),
                            ),
                          ]
                        : null,
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(active ? 10.5 : 12.5),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        thumbMedia,
                        // Subtle bottom vignette for crisp badge readability.
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withValues(alpha: 0.14),
                                  Colors.transparent,
                                  Colors.black.withValues(alpha: 0.18),
                                ],
                                stops: const [0, 0.45, 1],
                              ),
                            ),
                          ),
                        ),
                        // Sequential order number badge (1, 2, 3, ...).
                        Positioned(
                          left: 3,
                          top: 3,
                          child: Container(
                            key: ValueKey('batch-editor-order-$index'),
                            constraints: const BoxConstraints(minWidth: 17, minHeight: 17),
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: active ? scheme.primary : Colors.black.withValues(alpha: 0.62),
                              borderRadius: MewRadius.rPill,
                            ),
                            child: Text(
                              '${index + 1}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontSize: 10,
                                height: 1.0,
                                fontWeight: FontWeight.w800,
                                color: active ? scheme.onPrimary : Colors.white,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ),
                        // Subtle "edited" indicator badge at bottom-right.
                        if (item.isEdited)
                          Positioned(
                            right: 3,
                            bottom: 3,
                            child: Container(
                              key: ValueKey('batch-editor-edited-$index'),
                              width: 15,
                              height: 15,
                              decoration: BoxDecoration(
                                color: scheme.primary,
                                shape: BoxShape.circle,
                                border: Border.all(color: mew.elevatedSurface, width: 1.4),
                              ),
                              child: Icon(Icons.check_rounded, size: 9.5, color: scheme.onPrimary),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (active && canRemove)
              Positioned(
                right: -2,
                top: -4,
                child: Tooltip(
                  message: t('移除此图片', 'Remove photo'),
                  child: Semantics(
                    button: true,
                    label: t('移除第 ${index + 1} 张图片', 'Remove photo ${index + 1}'),
                    child: Pressable(
                      key: ValueKey('batch-editor-remove-$index'),
                      onTap: onRemove,
                      scale: 0.85,
                      child: Container(
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          color: scheme.inverseSurface,
                          shape: BoxShape.circle,
                          border: Border.all(color: mew.elevatedSurface, width: 1.6),
                        ),
                        child: Icon(Icons.close_rounded, size: 11.5, color: scheme.onInverseSurface),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Live cover preview of an already-decoded photo reflecting its exact current
/// crop frame and rotation inside the filmstrip thumbnail.
class _ThumbnailCropPainter extends CustomPainter {
  const _ThumbnailCropPainter({required this.image, required this.crop});

  final ui.Image image;
  final CropGeometry crop;

  @override
  void paint(Canvas canvas, Size size) {
    if (!crop.isReady || size.isEmpty) return;
    final region = crop.cropRect();
    if (region.isEmpty) return;
    final coverScale = math.max(size.width / region.width, size.height / region.height);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(coverScale);
    canvas.translate(-region.center.dx, -region.center.dy);
    _paintTurned(canvas, image, crop.quarterTurns, FilterQuality.low);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ThumbnailCropPainter oldDelegate) => true;
}

/// Ratio toggles along the bottom. Like Material 3 expressive toggle
/// buttons, the picked one turns from a pill into a rounded square.
class _CropAspectBar extends StatelessWidget {
  const _CropAspectBar({required this.selected, required this.onSelect});

  final CropAspect selected;
  final ValueChanged<CropAspect> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return SizedBox(
      height: 60,
      child: LayoutBuilder(
        builder: (context, box) {
          // Center the row cleanly on wide screens while keeping smooth
          // horizontal scrolling on phones.
          final minContentWidth = CropAspect.values.length * 68.0 + (CropAspect.values.length - 1) * 8.0;
          final sidePad = box.maxWidth > minContentWidth + 48 ? (box.maxWidth - minContentWidth) / 2 : 12.0;
          return ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.fromLTRB(sidePad, 8, sidePad, 12),
            itemCount: CropAspect.values.length,
            separatorBuilder: (context, i) => const SizedBox(width: 8),
            itemBuilder: (context, i) {
              final aspect = CropAspect.values[i];
              final checked = aspect == selected;
              return Semantics(
                button: true,
                selected: checked,
                child: Pressable(
                  key: ValueKey('image-editor-aspect-${aspect.name}'),
                  onTap: () => onSelect(aspect),
                  scale: 0.94,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeOutCubic,
                    constraints: const BoxConstraints(minWidth: 60),
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: checked ? scheme.primary : scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(checked ? 12 : 20),
                    ),
                    child: AnimatedDefaultTextStyle(
                      duration: const Duration(milliseconds: 240),
                      style: theme.textTheme.labelLarge!.copyWith(
                        color: checked ? scheme.onPrimary : scheme.onSurface,
                        fontWeight: checked ? FontWeight.w700 : FontWeight.w500,
                      ),
                      child: Text(aspect.label, maxLines: 1, softWrap: false),
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// The photo, a scrim over the part outside the frame, and the frame with
/// its corner (and, while free, edge) grips.
class _CropPainter extends CustomPainter {
  const _CropPainter({required this.image, required this.crop, required this.interacting});

  final ui.Image image;
  final CropGeometry crop;
  final bool interacting;

  @override
  void paint(Canvas canvas, Size size) {
    if (!crop.isReady) return;
    canvas.save();
    canvas.translate(crop.offset.dx, crop.offset.dy);
    canvas.scale(crop.scale);
    _paintTurned(canvas, image, crop.quarterTurns, FilterQuality.medium);
    canvas.restore();

    // Only the photo outside the frame is dimmed; around it is background.
    final visible = crop.imageRect.intersect(Offset.zero & size);
    if (visible.width > 0 && visible.height > 0) {
      canvas.drawPath(
        Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(visible)
          ..addRect(crop.frame),
        Paint()..color = _scrimColor,
      );
    }
    _paintFrame(canvas);
  }

  void _paintFrame(Canvas canvas) {
    final frame = crop.frame;
    if (interacting) {
      final thirds = Paint()
        ..color = _lineColor.withValues(alpha: 0.6)
        ..strokeWidth = 1;
      for (var i = 1; i <= 2; i++) {
        final x = frame.left + frame.width / 3 * i;
        final y = frame.top + frame.height / 3 * i;
        canvas.drawLine(Offset(x, frame.top), Offset(x, frame.bottom), thirds);
        canvas.drawLine(Offset(frame.left, y), Offset(frame.right, y), thirds);
      }
    }
    // Faint outline shadow keeps the frame legible on bright white screenshots.
    canvas.drawRect(
      frame,
      Paint()
        ..color = const Color(0x28000000)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    canvas.drawRect(
      frame,
      Paint()
        ..color = _lineColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );

    // Grips sit just outside the frame line, over a faint shadow so they stay
    // visible on bright photos.
    const width = 3.0;
    final length = math.min(20.0, math.min(frame.width, frame.height) / 2);
    final outer = frame.inflate(width / 2);
    final segments = <(Offset, Offset)>[
      (outer.topLeft, outer.topLeft + Offset(length, 0)),
      (outer.topLeft, outer.topLeft + Offset(0, length)),
      (outer.topRight, outer.topRight - Offset(length, 0)),
      (outer.topRight, outer.topRight + Offset(0, length)),
      (outer.bottomRight, outer.bottomRight - Offset(length, 0)),
      (outer.bottomRight, outer.bottomRight - Offset(0, length)),
      (outer.bottomLeft, outer.bottomLeft + Offset(length, 0)),
      (outer.bottomLeft, outer.bottomLeft - Offset(0, length)),
      // While the ratio is free the middle of every edge can be dragged too.
      if (crop.ratio == null) ...[
        (outer.topCenter - Offset(length / 2, 0), outer.topCenter + Offset(length / 2, 0)),
        (outer.bottomCenter - Offset(length / 2, 0), outer.bottomCenter + Offset(length / 2, 0)),
        (outer.centerLeft - Offset(0, length / 2), outer.centerLeft + Offset(0, length / 2)),
        (outer.centerRight - Offset(0, length / 2), outer.centerRight + Offset(0, length / 2)),
      ],
    ];
    final shadow = Paint()
      ..color = _shadowColor
      ..strokeWidth = width + 2
      ..strokeCap = StrokeCap.round;
    final grip = Paint()
      ..color = _lineColor
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    for (final (start, end) in segments) {
      canvas.drawLine(start, end, shadow);
    }
    for (final (start, end) in segments) {
      canvas.drawLine(start, end, grip);
    }
  }

  // The geometry is mutated in place, so there is nothing to compare against.
  @override
  bool shouldRepaint(covariant _CropPainter oldDelegate) => true;
}
