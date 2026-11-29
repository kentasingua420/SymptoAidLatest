import 'dart:async';
import 'dart:convert';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import '../constants.dart';

enum LocationAccessState {
  ready,
  serviceDisabled,
  permissionDenied,
  permissionDeniedForever,
}

class NearbyPlace {
  final String name;
  final String placeType;
  final String note;
  final String address;
  final String phone;
  final String openingHours;
  final double lat;
  final double lng;
  final int distanceMeters;
  final String distanceText;
  final String directionsUrl;
  final String mapsUrl;

  const NearbyPlace({
    required this.name,
    required this.placeType,
    required this.note,
    required this.address,
    required this.phone,
    required this.openingHours,
    required this.lat,
    required this.lng,
    required this.distanceMeters,
    required this.distanceText,
    required this.directionsUrl,
    required this.mapsUrl,
  });

  factory NearbyPlace.fromJson(Map<String, dynamic> json) {
    return NearbyPlace(
      name: (json['name'] ?? 'Nearby Place').toString(),
      placeType: (json['place_type'] ?? '').toString(),
      note: (json['note'] ?? '').toString(),
      address: (json['address'] ?? '').toString(),
      phone: (json['phone'] ?? '').toString(),
      openingHours: (json['opening_hours'] ?? '').toString(),
      lat: (json['lat'] as num?)?.toDouble() ?? 0.0,
      lng: (json['lng'] as num?)?.toDouble() ?? 0.0,
      distanceMeters: (json['distance_meters'] as num?)?.toInt() ?? 0,
      distanceText: (json['distance_text'] ?? '').toString(),
      directionsUrl: (json['directions_url'] ?? '').toString(),
      mapsUrl: (json['maps_url'] ?? '').toString(),
    );
  }
}

class NearbyPlacesResult {
  final String status;
  final String category;
  final bool usedGps;
  final String resolvedArea;
  final String detectedBarangay;
  final int searchRadiusM;
  final List<NearbyPlace> places;
  final String googleMapsSearchUrl;
  final String source;
  final String? notice;

  const NearbyPlacesResult({
    required this.status,
    required this.category,
    required this.usedGps,
    required this.resolvedArea,
    required this.detectedBarangay,
    required this.searchRadiusM,
    required this.places,
    required this.googleMapsSearchUrl,
    required this.source,
    this.notice,
  });
}

class NearbyPlacesService {
  static Future<String> getSavedProfileLocation() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final loc = (prefs.getString('user_location') ?? '').trim();
      if (loc.isEmpty || loc.toLowerCase() == 'not specified') {
        return '';
      }
      return loc;
    } catch (_) {
      return '';
    }
  }

  /// Checks whether the phone's GPS/Location service is enabled and app permission is granted.
  static Future<LocationAccessState> checkAndRequestLocationAccess({
    bool requestPermission = true,
  }) async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        return LocationAccessState.serviceDisabled;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied && requestPermission) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.deniedForever) {
        return LocationAccessState.permissionDeniedForever;
      }
      if (permission == LocationPermission.denied) {
        return LocationAccessState.permissionDenied;
      }
      return LocationAccessState.ready;
    } catch (_) {
      return LocationAccessState.serviceDisabled;
    }
  }

  static Future<bool> openLocationSettings() async {
    try {
      return await Geolocator.openLocationSettings();
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openAppSettings() async {
    try {
      return await Geolocator.openAppSettings();
    } catch (_) {
      return false;
    }
  }

  /// Acquires the device's current live GPS coordinates with indoors-friendly fallback.
  static Future<Position?> getLiveGpsPosition() async {
    try {
      return await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 10),
        ),
      );
    } catch (_) {
      try {
        return await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.medium,
            timeLimit: Duration(seconds: 6),
          ),
        );
      } catch (_) {
        try {
          return await Geolocator.getLastKnownPosition();
        } catch (_) {
          return null;
        }
      }
    }
  }

  static String buildFallbackGoogleMapsUrl({
    required String category,
    String? area,
    double? lat,
    double? lng,
  }) {
    final String term;
    if (category == 'barangay') {
      term = 'Barangay Health Center OR Barangay Hall';
    } else if (category == 'hospital') {
      term = 'Hospital Emergency Room';
    } else {
      term = 'Pharmacy Botika';
    }
    final cleanArea = (area ?? '').trim();
    final String query;
    if (lat != null && lng != null) {
      query = '$term near ${lat.toStringAsFixed(5)},${lng.toStringAsFixed(5)}';
    } else if (cleanArea.isNotEmpty) {
      query = '$term near $cleanArea, Philippines';
    } else {
      query = '$term near me';
    }
    return 'https://www.google.com/maps/search/?api=1&query=${Uri.encodeQueryComponent(query)}';
  }

  static Future<NearbyPlacesResult> fetchNearbyPlaces({
    required String category,
    double? lat,
    double? lng,
    String? manualLocation,
    String? notice,
  }) async {
    final locationQuery = (manualLocation ?? '').trim();
    final queryParams = <String, String>{
      'category': category,
      'radius': '3500',
    };
    if (lat != null && lng != null) {
      queryParams['lat'] = lat.toStringAsFixed(6);
      queryParams['lng'] = lng.toStringAsFixed(6);
    } else if (locationQuery.isNotEmpty) {
      queryParams['location'] = locationQuery;
    }

    final uri = Uri.parse('$backendUrl/api/nearby-places').replace(
      queryParameters: queryParams,
    );

    try {
      final response = await http.get(uri).timeout(const Duration(seconds: 20));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final rawPlaces = (data['places'] as List<dynamic>? ?? []);
        final places = rawPlaces
            .whereType<Map<String, dynamic>>()
            .map(NearbyPlace.fromJson)
            .toList();

        return NearbyPlacesResult(
          status: (data['status'] ?? 'ok').toString(),
          category: (data['category'] ?? category).toString(),
          usedGps: data['used_gps'] == true,
          resolvedArea: (data['resolved_area'] ?? locationQuery).toString(),
          detectedBarangay: (data['detected_barangay'] ?? '').toString(),
          searchRadiusM: (data['search_radius_m'] as num?)?.toInt() ?? 3500,
          places: places,
          googleMapsSearchUrl: (data['google_maps_search_url'] ?? '').toString().isNotEmpty
              ? data['google_maps_search_url'].toString()
              : buildFallbackGoogleMapsUrl(
                  category: category,
                  area: locationQuery,
                  lat: lat,
                  lng: lng,
                ),
          source: (data['source'] ?? 'OpenStreetMap').toString(),
          notice: notice,
        );
      }
    } catch (_) {
      // Fall through cleanly to Google Maps fallback below
    }

    return NearbyPlacesResult(
      status: 'fallback',
      category: category,
      usedGps: lat != null && lng != null,
      resolvedArea: locationQuery.isNotEmpty ? locationQuery : 'Your Area',
      detectedBarangay: '',
      searchRadiusM: 3500,
      places: const [],
      googleMapsSearchUrl: buildFallbackGoogleMapsUrl(
        category: category,
        area: locationQuery,
        lat: lat,
        lng: lng,
      ),
      source: 'Google Maps Direct Search',
      notice: notice ?? 'Could not reach map server — tap below to search directly on Google Maps.',
    );
  }

  static Future<bool> openExternalUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    try {
      final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (launched) return true;
      return await launchUrl(uri, mode: LaunchMode.platformDefault);
    } catch (_) {
      return false;
    }
  }
}
