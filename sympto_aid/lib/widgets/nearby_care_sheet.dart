import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import '../services/nearby_places_service.dart';
import '../utils/app_toast.dart';

class NearbyCareSheet extends StatefulWidget {
  final String initialCategory; // 'pharmacy' | 'barangay' | 'hospital'
  final List<String> recommendedMeds;

  const NearbyCareSheet({
    super.key,
    this.initialCategory = 'pharmacy',
    this.recommendedMeds = const [],
  });

  static Future<void> show(
    BuildContext context, {
    String initialCategory = 'pharmacy',
    List<String> recommendedMeds = const [],
  }) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => NearbyCareSheet(
        initialCategory: initialCategory,
        recommendedMeds: recommendedMeds,
      ),
    );
  }

  @override
  State<NearbyCareSheet> createState() => _NearbyCareSheetState();
}

class _NearbyCareSheetState extends State<NearbyCareSheet> with WidgetsBindingObserver {
  late String _category;
  final Map<String, NearbyPlacesResult> _tabCache = {};

  LocationAccessState _locationState = LocationAccessState.ready;
  Position? _livePosition;
  bool _isCheckingGps = true;
  bool _isFetchingPlaces = false;
  bool _waitingForSettingsReturn = false;
  bool _usingProfileFallback = false;
  String? _gpsLockError;
  NearbyPlacesResult? _currentResult;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _category = widget.initialCategory;
    _initGpsAndLoad();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Automatically lock GPS & load nearest spots the moment user turns Location ON and comes back!
    if (state == AppLifecycleState.resumed && _waitingForSettingsReturn) {
      _waitingForSettingsReturn = false;
      _initGpsAndLoad(forceGpsRefresh: true);
    }
  }

  Future<void> _initGpsAndLoad({
    String? categoryOverride,
    bool forceGpsRefresh = false,
  }) async {
    final targetCat = categoryOverride ?? _category;
    if (mounted) {
      setState(() {
        _category = targetCat;
        _usingProfileFallback = false;
        _gpsLockError = null;
        if (forceGpsRefresh || _livePosition == null) {
          _isCheckingGps = true;
        }
      });
    }

    // 1. Check Phone GPS / Location Permission first!
    final access = await NearbyPlacesService.checkAndRequestLocationAccess(
      requestPermission: true,
    );
    if (!mounted) return;

    if (access != LocationAccessState.ready) {
      setState(() {
        _locationState = access;
        _isCheckingGps = false;
        _isFetchingPlaces = false;
        _currentResult = null;
      });
      return;
    }

    // 2. Lock Live GPS coordinates (reusing locked coords when switching tabs)
    Position? pos = forceGpsRefresh ? null : _livePosition;
    if (pos == null) {
      pos = await NearbyPlacesService.getLiveGpsPosition();
      if (!mounted) return;
      if (pos == null) {
        setState(() {
          _locationState = LocationAccessState.ready;
          _isCheckingGps = false;
          _isFetchingPlaces = false;
          _gpsLockError =
              'Could not get your GPS signal right now. Please make sure Location is set to High Accuracy or step near a window, then tap Retry.';
        });
        return;
      }
      _livePosition = pos;
      _tabCache.clear();
    }

    setState(() {
      _locationState = LocationAccessState.ready;
      _isCheckingGps = false;
    });

    await _loadForCurrentCoords(targetCat, forceRefresh: forceGpsRefresh);
  }

  Future<void> _loadForCurrentCoords(String targetCat, {bool forceRefresh = false}) async {
    final pos = _livePosition;
    if (pos == null) return;

    final cacheKey = 'gps|$targetCat';
    if (!forceRefresh && _tabCache.containsKey(cacheKey)) {
      if (!mounted) return;
      setState(() {
        _category = targetCat;
        _currentResult = _tabCache[cacheKey];
        _isFetchingPlaces = false;
      });
      return;
    }

    if (mounted) {
      setState(() {
        _category = targetCat;
        _isFetchingPlaces = true;
      });
    }

    final result = await NearbyPlacesService.fetchNearbyPlaces(
      category: targetCat,
      lat: pos.latitude,
      lng: pos.longitude,
    );

    if (!mounted) return;
    _tabCache[cacheKey] = result;
    setState(() {
      _currentResult = result;
      _isFetchingPlaces = false;
    });
  }

  Future<void> _loadUsingProfileFallback(String targetCat) async {
    if (mounted) {
      setState(() {
        _category = targetCat;
        _usingProfileFallback = true;
        _isCheckingGps = false;
        _isFetchingPlaces = true;
        _gpsLockError = null;
      });
    }

    final savedLoc = await NearbyPlacesService.getSavedProfileLocation();
    final result = await NearbyPlacesService.fetchNearbyPlaces(
      category: targetCat,
      manualLocation: savedLoc,
      notice: 'Using your Medical Profile city. Turn on Phone Location (GPS) for exact nearest results.',
    );

    if (!mounted) return;
    setState(() {
      _currentResult = result;
      _isFetchingPlaces = false;
    });
  }

  Color _accentColor(String cat) {
    switch (cat) {
      case 'barangay':
        return const Color(0xFF00875A);
      case 'hospital':
        return const Color(0xFFDC2626);
      default:
        return const Color(0xFF1D4ED8);
    }
  }

  IconData _categoryIcon(String cat) {
    switch (cat) {
      case 'barangay':
        return Icons.account_balance_rounded;
      case 'hospital':
        return Icons.local_hospital_rounded;
      default:
        return Icons.local_pharmacy_rounded;
    }
  }

  String _headerTitle(String cat) {
    switch (cat) {
      case 'barangay':
        return 'Nearest Barangay Health Center';
      case 'hospital':
        return 'Nearest Hospital / Emergency Room';
      default:
        return 'Nearest Botika / Pharmacy';
    }
  }

  String _headerSubtitle(String cat) {
    switch (cat) {
      case 'barangay':
        return 'Ask at your nearest Barangay Health Center / Hall for free basic medicines';
      case 'hospital':
        return 'Proceed immediately to the nearest Emergency Room for urgent care';
      default:
        return 'Closest botikas & pharmacies sorted by your real-time GPS location';
    }
  }

  List<String> _extractCleanMedLabels() {
    final clean = <String>[];
    for (final raw in widget.recommendedMeds) {
      final t = raw.trim();
      if (t.isEmpty ||
          t.startsWith('⚠️') ||
          t.startsWith('🚨') ||
          t.toLowerCase().startsWith('note:') ||
          t.toLowerCase().contains('no specific over-the-counter') ||
          t.toLowerCase().contains('no otc pain reliever')) {
        continue;
      }
      var s = t
          .replaceFirst(RegExp(r'^\[12\+\s*Adult\]\s*', caseSensitive: false), '')
          .replaceFirst(RegExp(r'^\[<12\s*Kids\]\s*', caseSensitive: false), '');
      if (s.contains(' — ')) {
        s = s.split(' — ').first.trim();
      } else if (s.length > 48) {
        s = '${s.substring(0, 45)}...';
      }
      if (s.isNotEmpty && !clean.contains(s)) {
        clean.add(s);
      }
      if (clean.length >= 2) break;
    }
    return clean;
  }

  Future<void> _openUrl(String url) async {
    final ok = await NearbyPlacesService.openExternalUrl(url);
    if (!ok && mounted) {
      AppToast.show(
        context,
        message: 'Unable to open Google Maps on this device.',
        accentColor: const Color(0xFFD97706),
        icon: Icons.warning_amber_rounded,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = _accentColor(_category);
    final medLabels = _extractCleanMedLabels();
    final res = _currentResult;
    final bool needsLocationPrompt =
        !_isCheckingGps && !_usingProfileFallback && _locationState != LocationAccessState.ready;

    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      minChildSize: 0.55,
      maxChildSize: 0.94,
      expand: false,
      builder: (context, scrollController) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            children: [
              // Drag Handle
              const SizedBox(height: 10),
              Container(
                width: 44,
                height: 4.5,
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(10),
                ),
              ),

              // Header
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 12, 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(_categoryIcon(_category), color: accent, size: 22),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _headerTitle(_category),
                            style: const TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF0A2540),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _headerSubtitle(_category),
                            style: TextStyle(
                              fontSize: 12.2,
                              color: Colors.grey.shade600,
                              height: 1.3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: Color(0xFF475569)),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),

              // 3 Category Tabs
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Row(
                  children: [
                    _buildCategoryTab(
                      id: 'pharmacy',
                      label: 'Botika',
                      icon: Icons.local_pharmacy_rounded,
                      color: const Color(0xFF1D4ED8),
                    ),
                    const SizedBox(width: 8),
                    _buildCategoryTab(
                      id: 'barangay',
                      label: 'Nearest Brgy',
                      icon: Icons.account_balance_rounded,
                      color: const Color(0xFF00875A),
                    ),
                    const SizedBox(width: 8),
                    _buildCategoryTab(
                      id: 'hospital',
                      label: 'Hospital / ER',
                      icon: Icons.local_hospital_rounded,
                      color: const Color(0xFFDC2626),
                    ),
                  ],
                ),
              ),

              // Medicine Hint Banner
              if (medLabels.isNotEmpty && _category != 'hospital')
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.medication_outlined, size: 16, color: Color(0xFF1D4ED8)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _category == 'barangay'
                                ? 'Ask for: ${medLabels.join(' • ')} (depends on barangay supply)'
                                : 'Looking for: ${medLabels.join(' • ')}',
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFF1E3A8A),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

              // Live GPS Area Bar
              if (!_isCheckingGps && !_isFetchingPlaces && res != null && !needsLocationPrompt)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 12, 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            res.usedGps ? Icons.gps_fixed_rounded : Icons.location_city_rounded,
                            size: 15,
                            color: accent,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              res.usedGps
                                  ? 'Live GPS: ${res.resolvedArea}'
                                  : 'Area: ${res.resolvedArea}',
                              style: const TextStyle(
                                fontSize: 12.4,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF0A2540),
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (res.places.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: Text(
                                '${res.places.length} nearest',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.grey.shade600,
                                ),
                              ),
                            ),
                          Material(
                            color: Colors.transparent,
                            child: InkWell(
                              onTap: () => _initGpsAndLoad(forceGpsRefresh: true),
                              borderRadius: BorderRadius.circular(10),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                                decoration: BoxDecoration(
                                  color: accent.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: accent.withValues(alpha: 0.35)),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.refresh_rounded, size: 14, color: accent),
                                    const SizedBox(width: 4),
                                    Text(
                                      'Reload',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                        color: accent,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (res.notice != null && res.notice!.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            res.notice!,
                            style: const TextStyle(fontSize: 11.4, color: Color(0xFFB45309)),
                          ),
                        ),
                    ],
                  ),
                ),

              const Divider(height: 1, color: Color(0xFFE2E8F0)),

              // Main Content Area
              Expanded(
                child: _buildMainContent(
                  accent: accent,
                  needsLocationPrompt: needsLocationPrompt,
                  res: res,
                  scrollController: scrollController,
                ),
              ),

              // Bottom Google Maps Button (shown when results/fallback are visible)
              if (!needsLocationPrompt && !_isCheckingGps && _gpsLockError == null)
                SafeArea(
                  top: false,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      border: Border(top: BorderSide(color: Color(0xFFE2E8F0))),
                    ),
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () {
                          final fallbackUrl = (res?.googleMapsSearchUrl ?? '').isNotEmpty
                              ? res!.googleMapsSearchUrl
                              : NearbyPlacesService.buildFallbackGoogleMapsUrl(
                                  category: _category,
                                  lat: _livePosition?.latitude,
                                  lng: _livePosition?.longitude,
                                );
                          _openUrl(fallbackUrl);
                        },
                        icon: Icon(Icons.map_outlined, size: 18, color: accent),
                        label: Text(
                          _category == 'barangay'
                              ? 'View More Barangay Health Centers on Google Maps'
                              : _category == 'hospital'
                                  ? 'View More Hospitals / ER on Google Maps'
                                  : 'View More Botikas / Pharmacies on Google Maps',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 12.4,
                            color: accent,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
                          side: BorderSide(color: accent.withValues(alpha: 0.45)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMainContent({
    required Color accent,
    required bool needsLocationPrompt,
    required NearbyPlacesResult? res,
    required ScrollController scrollController,
  }) {
    if (_isCheckingGps || _isFetchingPlaces) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: accent, strokeWidth: 2.8),
            const SizedBox(height: 14),
            Text(
              _isCheckingGps
                  ? 'Detecting your exact phone location (GPS)...'
                  : _category == 'barangay'
                      ? 'Finding nearest Barangay Health Centers near you...'
                      : _category == 'hospital'
                          ? 'Finding nearest Hospitals & ER near you...'
                          : 'Finding nearest Botikas & Pharmacies near you...',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade700),
            ),
          ],
        ),
      );
    }

    if (needsLocationPrompt) {
      return _buildTurnOnLocationCard(accent);
    }

    if (_gpsLockError != null) {
      return _buildGpsErrorCard(accent);
    }

    if (res == null || res.places.isEmpty) {
      return _buildEmptyState(accent, res);
    }

    return RefreshIndicator(
      color: accent,
      onRefresh: () => _initGpsAndLoad(forceGpsRefresh: true),
      child: ListView.separated(
        controller: scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        itemCount: res.places.length,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (_, index) => _buildPlaceCard(
          res.places[index],
          accent,
          isClosest: index == 0,
        ),
      ),
    );
  }

  Widget _buildTurnOnLocationCard(Color accent) {
    final bool isServiceOff = _locationState == LocationAccessState.serviceDisabled;
    final bool isDeniedForever = _locationState == LocationAccessState.permissionDeniedForever;

    final String title = isServiceOff
        ? 'Turn On Your Phone Location (GPS)'
        : isDeniedForever
            ? 'Location Permission Disabled'
            : 'Allow Location Access';

    final String desc = isServiceOff
        ? 'Please turn on your phone\'s Location (GPS) so SymptoAid can automatically show the closest Botikas and Barangay Health Centers right near you.'
        : isDeniedForever
            ? 'Location permission is currently turned off in Android Settings. Enable it so SymptoAid can automatically find the nearest places around you.'
            : 'Allow SymptoAid to use your phone\'s location so the closest Botikas and Barangay Health Centers appear first automatically.';

    final String primaryLabel = isServiceOff
        ? 'Turn On Location'
        : isDeniedForever
            ? 'Open App Settings'
            : 'Allow Location';

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: Icon(
                isServiceOff ? Icons.location_off_rounded : Icons.my_location_rounded,
                size: 40,
                color: accent,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                color: Color(0xFF0A2540),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              desc,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade600, height: 1.45),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () async {
                  if (isServiceOff) {
                    _waitingForSettingsReturn = true;
                    await NearbyPlacesService.openLocationSettings();
                  } else if (isDeniedForever) {
                    _waitingForSettingsReturn = true;
                    await NearbyPlacesService.openAppSettings();
                  } else {
                    await _initGpsAndLoad(forceGpsRefresh: true);
                  }
                },
                icon: Icon(
                  isServiceOff ? Icons.location_on_rounded : Icons.settings_rounded,
                  size: 19,
                ),
                label: Text(
                  primaryLabel,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => _initGpsAndLoad(forceGpsRefresh: true),
                icon: Icon(Icons.refresh_rounded, size: 17, color: accent),
                label: Text(
                  'I Already Turned It On — Detect Now',
                  style: TextStyle(fontSize: 12.6, fontWeight: FontWeight.w700, color: accent),
                ),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  side: BorderSide(color: accent.withValues(alpha: 0.4)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => _loadUsingProfileFallback(_category),
              child: Text(
                'Use my saved Medical Profile city instead',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGpsErrorCard(Color accent) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.gps_not_fixed_rounded, size: 42, color: accent.withValues(alpha: 0.7)),
            const SizedBox(height: 12),
            const Text(
              'Weak GPS Signal Indoors',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: Color(0xFF0A2540)),
            ),
            const SizedBox(height: 6),
            Text(
              _gpsLockError!,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.8, color: Colors.grey.shade600, height: 1.4),
            ),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: () => _initGpsAndLoad(forceGpsRefresh: true),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Retry Live GPS'),
              style: ElevatedButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: () => _loadUsingProfileFallback(_category),
              child: Text(
                'Use my saved Medical Profile city instead',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCategoryTab({
    required String id,
    required String label,
    required IconData icon,
    required Color color,
  }) {
    final isSelected = _category == id;
    return Expanded(
      child: InkWell(
        onTap: () {
          if (_category == id) return;
          if (_usingProfileFallback) {
            _loadUsingProfileFallback(id);
          } else if (_livePosition != null && _locationState == LocationAccessState.ready) {
            _loadForCurrentCoords(id);
          } else {
            _initGpsAndLoad(categoryOverride: id);
          }
        },
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
          decoration: BoxDecoration(
            color: isSelected ? color : const Color(0xFFF5F8FC),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isSelected ? color : const Color(0xFFE2E8F0),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 15, color: isSelected ? Colors.white : color),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.8,
                    fontWeight: FontWeight.w700,
                    color: isSelected ? Colors.white : const Color(0xFF0A2540),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPlaceCard(NearbyPlace place, Color accent, {bool isClosest = false}) {
    final isBarangayHealth = place.placeType.toLowerCase().contains('barangay');
    final badgeColor = isBarangayHealth ? const Color(0xFF00875A) : accent;

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: isClosest ? badgeColor.withValues(alpha: 0.04) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isClosest ? badgeColor.withValues(alpha: 0.45) : const Color(0xFFE2E8F0),
          width: isClosest ? 1.3 : 1.0,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  place.name,
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0A2540),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  place.distanceText,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: badgeColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (isClosest)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                  decoration: BoxDecoration(
                    color: badgeColor,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Text(
                    'CLOSEST TO YOU',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      letterSpacing: 0.3,
                    ),
                  ),
                ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: badgeColor.withValues(alpha: 0.35)),
                ),
                child: Text(
                  place.placeType,
                  style: TextStyle(
                    fontSize: 10.8,
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
              ),
              if (place.openingHours.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF3C7),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    place.openingHours,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF92400E),
                    ),
                  ),
                ),
            ],
          ),
          if (place.note.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              place.note,
              style: TextStyle(fontSize: 12.2, color: Colors.grey.shade700, height: 1.3),
            ),
          ],
          if (place.address.isNotEmpty) ...[
            const SizedBox(height: 5),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.place_outlined, size: 14, color: Colors.grey.shade600),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    place.address,
                    style: TextStyle(fontSize: 11.8, color: Colors.grey.shade600),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: () => _openUrl(place.directionsUrl),
                  icon: const Icon(Icons.directions_rounded, size: 16),
                  label: const Text(
                    'Get Directions',
                    style: TextStyle(fontSize: 12.4, fontWeight: FontWeight.w700),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: badgeColor,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => _openUrl(place.mapsUrl),
                icon: Icon(Icons.open_in_new_rounded, size: 15, color: badgeColor),
                label: Text(
                  'Map',
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 12),
                  side: BorderSide(color: badgeColor.withValues(alpha: 0.4)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(Color accent, NearbyPlacesResult? res) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_categoryIcon(_category), size: 42, color: accent.withValues(alpha: 0.55)),
            const SizedBox(height: 12),
            const Text(
              'No mapped spots found right here yet',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                color: Color(0xFF0A2540),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Some smaller neighborhood botikas or health stations are not yet pinned on OpenStreetMap. Tap below to view all nearby spots directly on Google Maps.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.6, color: Colors.grey.shade600, height: 1.4),
            ),
            const SizedBox(height: 14),
            ElevatedButton.icon(
              onPressed: () {
                final url = (res?.googleMapsSearchUrl ?? '').isNotEmpty
                    ? res!.googleMapsSearchUrl
                    : NearbyPlacesService.buildFallbackGoogleMapsUrl(
                        category: _category,
                        lat: _livePosition?.latitude,
                        lng: _livePosition?.longitude,
                      );
                _openUrl(url);
              },
              icon: const Icon(Icons.map_rounded, size: 18),
              label: const Text('Open in Google Maps'),
              style: ElevatedButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
