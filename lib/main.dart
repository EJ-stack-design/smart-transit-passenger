import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'firebase_options.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:http/http.dart' as http;
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(
    RemoteMessage message) async {
  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  debugPrint('Background message received: ${message.messageId}');
}

final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
    FlutterLocalNotificationsPlugin();

const AndroidNotificationChannel notificationChannel =
    AndroidNotificationChannel(
  'smart_transit_notifications',
  'Smart Transit Notifications',
  description: 'Notifications for approaching pickup and destination stops',
  importance: Importance.max,
  playSound: true,
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const AndroidInitializationSettings androidSettings =
      AndroidInitializationSettings('@mipmap/ic_launcher');

  const DarwinInitializationSettings iosSettings =
      DarwinInitializationSettings(
    requestAlertPermission: false,
    requestBadgePermission: false,
    requestSoundPermission: false,
  );

  const InitializationSettings initializationSettings =
      InitializationSettings(
    android: androidSettings,
    iOS: iosSettings,
  );

  await flutterLocalNotificationsPlugin.initialize(
    settings: initializationSettings,
  );

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(notificationChannel);

  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  FirebaseMessaging.onBackgroundMessage(
    firebaseMessagingBackgroundHandler,
  );

  await FirebaseMessaging.instance.requestPermission(
    alert: true,
    badge: true,
    sound: true,
  );

  final fcmToken = await FirebaseMessaging.instance.getToken();

  debugPrint('FCM TOKEN: $fcmToken');

  FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
  final notification = message.notification;

    final title = notification?.title ??
        message.data['title'] ??
        'Smart Transit';

    final body = notification?.body ??
        message.data['body'] ??
        'You have a new transit notification.';

    await flutterLocalNotificationsPlugin.show(
      id: message.hashCode,
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'smart_transit_notifications',
          'Smart Transit Notifications',
          channelDescription:
              'Notifications for approaching pickup and destination stops',
          importance: Importance.max,
          priority: Priority.high,
          playSound: true,
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      ),
    );

    debugPrint('Foreground notification displayed: $title');
  });

  runApp(const SmartTransitApp());
}

class SmartTransitApp extends StatelessWidget {
  const SmartTransitApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Smart Transit',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: const HomeScreen(),
    );
  }
}

// --------------------------------------------------
// HOME SCREEN
// --------------------------------------------------



class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const String locationBaseUrl =
      'https://smart-transit-backend.onrender.com';
  static const String _passengerTokenKey = 'smart_transit_passenger_token';
  static const String _deviceIdKey = 'smart_transit_device_id';

  String? passengerToken;
  StreamSubscription<Position>? positionSubscription;
  Future<void>? pendingLocationUpdate;

  bool sharing = false;
  bool loading = false;
  bool stopRequested = false;

  String statusMessage = 'Location sharing is off.';

  @override
  void initState() {
    super.initState();
    unawaited(_restorePassengerSession());
  }

  Future<String> _getOrCreateDeviceId(SharedPreferences prefs) async {
    final savedId = prefs.getString(_deviceIdKey);
    if (savedId != null && savedId.isNotEmpty) return savedId;

    final random = math.Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    final deviceId = bytes
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();

    await prefs.setString(_deviceIdKey, deviceId);
    return deviceId;
  }

  Future<void> _restorePassengerSession() async {
    if (!mounted || loading) return;

    setState(() {
      loading = true;
      statusMessage = 'Checking your previous location-sharing session...';
    });

    try {
      final prefs = await SharedPreferences.getInstance();
      final savedToken = prefs.getString(_passengerTokenKey);

      if (savedToken == null || savedToken.isEmpty) {
        passengerToken = null;
        if (mounted) {
          setState(() {
            sharing = false;
            statusMessage = 'Location sharing is off.';
          });
        }
        return;
      }

      passengerToken = savedToken;
      final response = await http
          .get(
            Uri.parse('$locationBaseUrl/api/passengers/session'),
            headers: {'Authorization': 'Bearer $savedToken'},
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode == 401) {
        await prefs.remove(_passengerTokenKey);
        passengerToken = null;
        if (mounted) {
          setState(() {
            sharing = false;
            statusMessage = 'Your previous session expired. Enable sharing to start again.';
          });
        }
        return;
      }

      if (response.statusCode != 200) {
        throw Exception('Could not verify the previous session (HTTP ${response.statusCode}).');
      }

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 20),
        ),
      );
      await sendLocation(position, savedToken);

      if (!mounted) return;
      stopRequested = false;
      _startPositionStream();
      setState(() {
        sharing = true;
        statusMessage = 'Previous location-sharing session restored.';
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage = 'Could not restore your previous session: ${friendlyError(error)}';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  void _startPositionStream() {
    if (positionSubscription != null) return;

    final LocationSettings locationSettings =
        defaultTargetPlatform == TargetPlatform.iOS
            ? AppleSettings(
                accuracy: LocationAccuracy.high,
                distanceFilter: 5,
                allowBackgroundLocationUpdates: true,
                showBackgroundLocationIndicator: true,
                pauseLocationUpdatesAutomatically: false,
              )
            : const LocationSettings(
                accuracy: LocationAccuracy.high,
                distanceFilter: 5,
              );

    positionSubscription = Geolocator.getPositionStream(
      locationSettings: locationSettings,
    ).listen(
      _handlePosition,
      onError: (Object error) {
        if (!mounted || stopRequested) return;
        setState(() {
          statusMessage = 'GPS update error: ${friendlyError(error)}';
        });
      },
    );
  }

  Future<void> startSharing() async {
    if (loading || sharing || positionSubscription != null) return;

    setState(() {
      loading = true;
      statusMessage = 'Checking location permission...';
    });

    String? token = passengerToken;
    bool createdNewSession = false;

    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();

      if (!serviceEnabled) {
        throw Exception(
          'Location services are off. Turn on GPS and try again.',
        );
      }

      LocationPermission permission = await Geolocator.checkPermission();

      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        throw Exception(
          'Location permission was not granted. '
          'Allow location access in your phone settings.',
        );
      }

      if (permission == LocationPermission.unableToDetermine) {
        throw Exception('Unable to determine location permission.');
      }

      if (!mounted) return;

      setState(() {
        statusMessage = 'Connecting to Smart Transit server...';
      });

      final prefs = await SharedPreferences.getInstance();
      final deviceId = await _getOrCreateDeviceId(prefs);
      token ??= prefs.getString(_passengerTokenKey);

      // Validate a locally saved token before using it. If it expired,
      // create/reuse the device's server-side session below.
      if (token != null) {
        final checkResponse = await http
            .get(
              Uri.parse('$locationBaseUrl/api/passengers/session'),
              headers: {'Authorization': 'Bearer $token'},
            )
            .timeout(const Duration(seconds: 10));

        if (checkResponse.statusCode == 401) {
          await prefs.remove(_passengerTokenKey);
          token = null;
          passengerToken = null;
        } else if (checkResponse.statusCode != 200) {
          throw Exception(
            'Could not verify the saved passenger session '
            '(HTTP ${checkResponse.statusCode}).',
          );
        }
      }

      if (token == null) {
        final sessionResponse = await http
            .post(
              Uri.parse('$locationBaseUrl/api/passengers/session'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'deviceId': deviceId}),
            )
            .timeout(const Duration(seconds: 10));

        if (sessionResponse.statusCode != 200 &&
            sessionResponse.statusCode != 201) {
          throw Exception(
            'Server could not create or reuse a passenger session '
            '(HTTP ${sessionResponse.statusCode}): ${sessionResponse.body}',
          );
        }

        final sessionData = jsonDecode(sessionResponse.body);

        if (sessionData is! Map ||
            sessionData['token'] is! String ||
            (sessionData['token'] as String).isEmpty) {
          throw Exception('The server returned an invalid session.');
        }

        token = sessionData['token'] as String;
        createdNewSession = sessionData['reused'] != true;
        await prefs.setString(_passengerTokenKey, token);
      }

      passengerToken = token;

      if (!mounted) {
        final removed = await _deletePassengerSession(token);
        if (removed) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove(_passengerTokenKey);
        }
        return;
      }

      setState(() {
        statusMessage = 'Getting your GPS location...';
      });

      final initialPosition = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 5,
          timeLimit: Duration(seconds: 20),
        ),
      );

      if (!mounted) {
        final removed = await _deletePassengerSession(token);
        if (removed) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove(_passengerTokenKey);
        }
        return;
      }

      setState(() {
        statusMessage = 'Sending your location to the server...';
      });

      await sendLocation(initialPosition, token);

      if (!mounted) {
        final removed = await _deletePassengerSession(token);
        if (removed) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.remove(_passengerTokenKey);
        }
        return;
      }

      stopRequested = false;
      _startPositionStream();

      setState(() {
        sharing = true;
        statusMessage = 'Your location is being shared.';
      });
    } catch (error) {
      await positionSubscription?.cancel();
      positionSubscription = null;
      stopRequested = true;

      // If this attempt created a new session but failed to start,
      // remove that session. Keep its token if removal cannot be confirmed.
      if (createdNewSession && token != null) {
        try {
          final removed = await _deletePassengerSession(token);
          if (removed) {
            passengerToken = null;
            final prefs = await SharedPreferences.getInstance();
            await prefs.remove(_passengerTokenKey);
          }
        } catch (_) {
          passengerToken = token;
        }
      }

      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage = friendlyError(error);
          if (passengerToken != null) {
            statusMessage +=
                ' Previous session cleanup is pending. '
                'Use the button to retry disabling it.';
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  void _handlePosition(Position position) {
    final token = passengerToken;

    if (token == null ||
        !sharing ||
        stopRequested ||
        pendingLocationUpdate != null) {
      return;
    }

    final update = _sendPositionAndReport(position, token);
    pendingLocationUpdate = update;

    update.whenComplete(() {
      if (identical(pendingLocationUpdate, update)) {
        pendingLocationUpdate = null;
      }
    });
  }

  Future<void> _sendPositionAndReport(
    Position position,
    String token,
  ) async {
    try {
      await sendLocation(position, token);

      if (mounted && sharing && !stopRequested) {
        setState(() {
          statusMessage = 'Your location is being shared.';
        });
      }
    } catch (error) {
      if (mounted && sharing && !stopRequested) {
        setState(() {
          statusMessage = 'Location update failed: ${friendlyError(error)}';
        });
      }
    }
  }

  Future<void> sendLocation(Position position, String token) async {
    final response = await http
        .post(
          Uri.parse('$locationBaseUrl/api/passengers/location'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $token',
          },
          body: jsonEncode({
            'latitude': position.latitude,
            'longitude': position.longitude,
          }),
        )
        .timeout(const Duration(seconds: 10));

    if (response.statusCode == 401) {
      throw Exception(
        'Passenger session expired. Disable sharing and enable it again.',
      );
    }

    if (response.statusCode != 200) {
      String serverMessage = '';

      try {
        final body = jsonDecode(response.body);
        if (body is Map && body['error'] != null) {
          serverMessage = body['error'].toString();
        }
      } catch (_) {
        // The server response was not JSON.
      }

      throw Exception(
        serverMessage.isNotEmpty
            ? '$serverMessage (HTTP ${response.statusCode})'
            : 'Location update rejected (HTTP ${response.statusCode}).',
      );
    }
  }

  Future<bool> _deletePassengerSession(String token) async {
    final response = await http
        .delete(
          Uri.parse('$locationBaseUrl/api/passengers/location'),
          headers: {'Authorization': 'Bearer $token'},
        )
        .timeout(const Duration(seconds: 10));

    return response.statusCode == 200;
  }

  Future<bool> stopSharing() async {
    if (loading) return false;

    if (!sharing &&
        passengerToken == null &&
        positionSubscription == null) {
      return true;
    }

    setState(() {
      loading = true;
      statusMessage = 'Stopping location updates...';
    });

    stopRequested = true;

    try {
      final subscription = positionSubscription;
      positionSubscription = null;
      await subscription?.cancel();

      // Wait for an update already in progress before deleting the server
      // record, so a late location POST cannot race with the DELETE request.
      final pendingUpdate = pendingLocationUpdate;
      if (pendingUpdate != null) {
        await pendingUpdate;
      }

      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage = 'Removing your location from the server...';
        });
      }

      final token = passengerToken;

      if (token != null) {
        final removed = await _deletePassengerSession(token);

        if (!removed) {
          throw Exception(
            'The server could not confirm location removal. '
            'Check your connection and retry.',
          );
        }
      }

      passengerToken = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_passengerTokenKey);

      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage = 'Location sharing is off.';
        });
      }

      return true;
    } catch (error) {
      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage =
              'GPS updates have stopped on this device, but server cleanup '
              'could not be confirmed: ${friendlyError(error)} '
              'Tap the button to retry.';
        });
      }

      return false;
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  String friendlyError(Object error) {
    final message = error.toString().replaceFirst('Exception: ', '');

    if (error is TimeoutException) {
      return 'Request timed out. Check GPS and your network.';
    }

    if (error is LocationServiceDisabledException) {
      return 'Phone location services are disabled.';
    }

    if (error is PermissionDeniedException) {
      return 'Location permission was denied.';
    }

    if (message.contains('SocketException') ||
        message.contains('Connection refused') ||
        message.contains('Failed host lookup')) {
      return 'Cannot reach the Smart Transit server. Check your internet connection.';
    }

    if (message.contains('TimeoutException') || message.contains('Timeout')) {
      return 'Timed out waiting for GPS or the server. Try again.';
    }

    return message;
  }

  @override
  void dispose() {
    // Do not delete the server session merely because this widget is disposed.
    // The passenger explicitly stops sharing with the dashboard control.
    stopRequested = true;
    positionSubscription?.cancel();
    super.dispose();
  }

  Future<void> _handleBackNavigation() async {
    if (loading) return;

    final shouldExit = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Stop location sharing?'),
        content: const Text(
          'Your location is currently shared with Smart Transit. '
          'Stop sharing and remove your active location session before exiting?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Stay'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Stop and Exit'),
          ),
        ],
      ),
    );

    if (shouldExit != true || !mounted) return;

    final stopped = await stopSharing();

    if (stopped && mounted) {
      SystemNavigator.pop();
    }
  }

  Widget buildLocationSharingCard() {
    final cleanupPending = !sharing && passengerToken != null;

    final statusColor = sharing
        ? Colors.green
        : cleanupPending
            ? Colors.orange
            : Colors.grey;

    final buttonLabel = sharing
        ? 'Disable Location Sharing'
        : cleanupPending
            ? 'Retry Location Cleanup'
            : 'Enable Location Sharing';

    return Card(
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  sharing ? Icons.location_on : Icons.location_off,
                  color: statusColor,
                  size: 30,
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    'Location Sharing',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    sharing
                        ? 'ON'
                        : cleanupPending
                            ? 'CLEANUP'
                            : 'OFF',
                    style: TextStyle(
                      color: statusColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              statusMessage,
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: loading
                    ? null
                    : () {
                        if (sharing || cleanupPending) {
                          stopSharing();
                        } else {
                          startSharing();
                        }
                      },
                icon: Icon(
                  sharing || cleanupPending
                      ? Icons.location_off
                      : Icons.my_location,
                ),
                label: Text(buttonLabel),
                style: FilledButton.styleFrom(
                  backgroundColor:
                      sharing || cleanupPending ? Colors.red : Colors.blue,
                ),
              ),
            ),
            if (loading) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            const SizedBox(height: 8),
            const Text(
              'Your current location is shared with Smart Transit only '
              'while sharing is enabled. You can turn it off at any time.',
              style: TextStyle(
                fontSize: 12,
                color: Colors.grey,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !sharing && passengerToken == null && !loading,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && (sharing || passengerToken != null)) {
          _handleBackNavigation();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Smart Transit'),
          centerTitle: true,
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 25),
              const Icon(
                Icons.airport_shuttle,
                size: 90,
                color: Colors.blue,
              ),
              const SizedBox(height: 20),
              const Text(
                'Welcome to Smart Transit',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 25,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                'Track commuter vehicles and view estimated arrival times.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16),
              ),
              const SizedBox(height: 25),

              buildLocationSharingCard(),

              const SizedBox(height: 15),
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const LiveTrackingScreen(),
                    ),
                  );
                },
                icon: const Icon(Icons.location_on),
                label: const Text('View Live Tracking'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}


// --------------------------------------------------
// LIVE TRACKING SCREEN
// --------------------------------------------------

class LiveTrackingScreen extends StatefulWidget {
  const LiveTrackingScreen({super.key});

  @override
  State<LiveTrackingScreen> createState() => _LiveTrackingScreenState();
}

class _LiveTrackingScreenState extends State<LiveTrackingScreen> {
  // Replace this with your computer's current IPv4 address.
  // The phone and computer must be on the same Wi-Fi for this LAN URL.
  final String backendUrl = 'https://smart-transit-backend.onrender.com/api/vehicles';

  final MapController mapController = MapController();

  // Approximate terminal/town coordinates. Verify the exact terminal entrances
  // before using the route for real passenger ETA calculations.
  static const LatLng silagoTerminal = LatLng(10.52854, 125.16232);
  static const LatLng sogodTerminal = LatLng(10.38403, 124.98300);

  // Ordered coastal-road waypoints following the route drawn in red by the user:
  // Silago -> Hinunangan -> Hinundayan -> Anahawan -> San Juan ->
  // Saint Bernard -> Sogod. OSRM routes along roads between these points.
  static const List<LatLng> coastalRouteWaypoints = [
    silagoTerminal,
    LatLng(10.41571, 125.18758), // Hinunangan (approximate town center)
    LatLng(10.35110, 125.25100), // Hinundayan (approximate town center)
    LatLng(10.27443, 125.25815), // Anahawan (approximate town center)
    LatLng(10.26410, 125.17350), // San Juan / Cabalian (approximate)
    LatLng(10.28010, 125.13830), // Saint Bernard (approximate town center)
    sogodTerminal,
  ];

  LatLng vehicleLocation = silagoTerminal;
  // Smooth vehicle marker animation
  LatLng? markerStartLocation;
  LatLng? markerTargetLocation;
  DateTime? markerAnimationStart;

  Timer? markerAnimationTimer;

  static const Duration markerAnimationDuration =
      Duration(seconds: 5);

  // This list is populated with the actual road geometry returned by OSRM.
  List<LatLng> roadRoutePoints = [];
  bool isLoadingRoute = true;
  String routeMessage = 'Loading coastal road route...';
  // Route progress information
  double routeProgress = 0.0;
  String routeProgressText = 'Waiting for GPS';

  String vehicleId = 'Loading...';
  String selectedDirection = 'Silago Terminal → Sogod Terminal';

  // Firebase notification token
  String? fcmToken;

  // Listen for changes to the Firebase token
  StreamSubscription<String>? fcmTokenRefreshSubscription;

  String? lastRegisteredSubscriptionKey;

  String? selectedPickup;
  String? selectedDestination;

  // Available passenger pickup and destination locations
  static const List<String> routeStops = [
    'Silago',
    'Hinunangan',
    'Hinundayan',
    'Anahawan',
    'San Juan',
    'Saint Bernard',
    'Sogod',
  ];

  // Reverse the available stops based on travel direction
  List<String> get availableStops {
    if (selectedDirection == 'Sogod Terminal → Silago Terminal') {
      return routeStops.reversed.toList();
    }

    return routeStops;
  }

  // Only allow destinations after the selected pickup location
  List<String> get availableDestinations {
    if (selectedPickup == null) {
      return [];
    }

    final pickupIndex = availableStops.indexOf(selectedPickup!);

    if (pickupIndex == -1) {
      return [];
    }

    return availableStops.sublist(pickupIndex + 1);
  }

  List<LatLng> get selectedRouteWaypoints {
    if (selectedDirection == 'Sogod Terminal → Silago Terminal') {
      return coastalRouteWaypoints.reversed.toList();
    }

    return coastalRouteWaypoints;
  }
  String vehicleStatus = 'Loading...';
  String connectionStatus = 'Checking connection...';
  String eta = 'Loading...';
  String speed = 'Loading...';
  String distanceRemaining = 'Loading...';
  String capacityStatus = 'available';
  String lastUpdated = 'Loading...';
  String gpsStatus = 'Waiting for GPS';

  Timer? timer;
  bool mapReady = false;

  @override
  void initState() {
    super.initState();

    fetchRoadRoute();
    fetchVehicleData();
    initializeFcmToken();

    // Refresh vehicle data every 5 seconds.
    timer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => fetchVehicleData(),
    );
  }


  Future<void> initializeFcmToken() async {
    try {
      // Listen for Firebase token changes
      fcmTokenRefreshSubscription =
          FirebaseMessaging.instance.onTokenRefresh.listen((newToken) {
        fcmToken = newToken;

        registerNotificationSubscription();

        debugPrint('FCM token refreshed successfully');
      });

      // Get the current Firebase token
      final token = await FirebaseMessaging.instance.getToken();

      if (!mounted) return;

      setState(() {
        fcmToken = token;
      });

      registerNotificationSubscription();

      debugPrint(
        'FCM token available: ${fcmToken != null}',
      );

    } catch (error) {
      debugPrint('Failed to get FCM token: $error');
    }
  }


  Future<void> registerNotificationSubscription() async {
    if (fcmToken == null ||
        vehicleId == 'Loading...' ||
        vehicleId == 'None' ||
        selectedPickup == null ||
        selectedDestination == null) {
      debugPrint('Notification subscription: waiting for selections');
      return;
    }

    try {
      final response = await http.post(
        Uri.parse(
          'https://smart-transit-backend.onrender.com/api/passenger/notifications/subscribe',
        ),
        headers: {
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'fcmToken': fcmToken,
          'vehicleId': vehicleId,
          'direction': selectedDirection,
          'pickupStop': selectedPickup,
          'destinationStop': selectedDestination,
        }),
      );

      if (response.statusCode == 200) {
        debugPrint('Notification subscription registered successfully');
      } else {
        debugPrint('Subscription failed: ${response.body}');
      }
    } catch (error) {
      debugPrint('Subscription API error: $error');
    }
  }


  // --------------------------------------------------
  // FETCH REAL ROAD GEOMETRY FROM OSRM
  // --------------------------------------------------

  Future<void> fetchRoadRoute() async {
    if (mounted) {
      setState(() {
        isLoadingRoute = true;
        routeMessage = 'Loading coastal road route...';
      });
    }

    try {
      // OSRM expects longitude,latitude pairs. Pass the waypoints in the
      // order of the user's marked coastal route so the router cannot choose
      // the shorter inland shortcut between Silago and Sogod.
      final coordinatePath = selectedRouteWaypoints
        .map((point) => '${point.longitude},${point.latitude}')
        .join(';');

      final routeUri = Uri.https(
        'router.project-osrm.org',
        '/route/v1/driving/$coordinatePath',
        {
          'overview': 'full',
          'geometries': 'geojson',
          'steps': 'false',
          'continue_straight': 'true',
        },
      );

      final response = await http
          .get(routeUri)
          .timeout(const Duration(seconds: 20));

      if (response.statusCode != 200) {
        throw Exception('Routing service returned ${response.statusCode}');
      }

      final data = jsonDecode(response.body) as Map<String, dynamic>;

      if (data['code'] != 'Ok' ||
          data['routes'] == null ||
          (data['routes'] as List).isEmpty) {
        throw Exception('No driving route was found through the coastal waypoints.');
      }

      final firstRoute = (data['routes'] as List).first as Map<String, dynamic>;
      final geometry = firstRoute['geometry'] as Map<String, dynamic>;
      final coordinates = geometry['coordinates'] as List;

      // GeoJSON coordinates are [longitude, latitude].
      final points = coordinates.map<LatLng>((coordinate) {
        final pair = coordinate as List;
        return LatLng(
          (pair[1] as num).toDouble(),
          (pair[0] as num).toDouble(),
        );
      }).toList();

      if (points.length < 2) {
        throw Exception('The routing service returned insufficient route points.');
      }

      if (!mounted) return;

      setState(() {
        roadRoutePoints = points;
        isLoadingRoute = false;
        routeMessage = 'Coastal road route loaded (${points.length} points)';
      });

      fitMapToRoute();
    } catch (error) {
      if (!mounted) return;

      setState(() {
        isLoadingRoute = false;
        routeMessage = 'Could not load coastal route: $error';
        roadRoutePoints = [];
      });

      debugPrint('Road routing error: $error');
    }
  }


  void calculateRouteProgress(LatLng currentLocation) {
    if (roadRoutePoints.length < 2) {
      setState(() {
        routeProgressText = 'Waiting for route';
      });
      return;
    }

    const distance = Distance();

    double totalDistance = 0;
    double distanceAlongRoute = 0;
    double nearestDistance = double.infinity;

    for (int i = 0; i < roadRoutePoints.length - 1; i++) {
      final start = roadRoutePoints[i];
      final end = roadRoutePoints[i + 1];

      final segmentDistance =
          distance.as(LengthUnit.Meter, start, end);

      totalDistance += segmentDistance;

      // Convert coordinates to a local plane for projection.
      final averageLatitude =
          (start.latitude + end.latitude) / 2;

      final longitudeScale =
          math.cos(averageLatitude * math.pi / 180);

      final startX = start.longitude * longitudeScale;
      final startY = start.latitude;

      final endX = end.longitude * longitudeScale;
      final endY = end.latitude;

      final currentX =
          currentLocation.longitude * longitudeScale;
      final currentY = currentLocation.latitude;
      final dx = endX - startX;
      final dy = endY - startY;

      final lengthSquared = dx * dx + dy * dy;

      double t = 0;

      if (lengthSquared > 0) {
        t = (((currentX - startX) * dx +
                    (currentY - startY) * dy) /
                lengthSquared)
            .clamp(0.0, 1.0);
      }

      final projectedPoint = LatLng(
        start.latitude + (end.latitude - start.latitude) * t,
        start.longitude + (end.longitude - start.longitude) * t,
      );

      final distanceFromRoute = distance.as(
        LengthUnit.Meter,
        currentLocation,
        projectedPoint,
      );

      if (distanceFromRoute < nearestDistance) {
        nearestDistance = distanceFromRoute;
        distanceAlongRoute =
            totalDistance - segmentDistance + segmentDistance * t;
      }
    }

    if (totalDistance <= 0) return;

    // Avoid displaying misleading progress when the van is
    // too far away from the selected road route.
    if (nearestDistance > 500) {
      setState(() {
        routeProgressText = 'Vehicle off route';
      });
      return;
    }

    final progress =
        (distanceAlongRoute / totalDistance).clamp(0.0, 1.0);

    setState(() {
      routeProgress = progress;
      routeProgressText =
          '${(progress * 100).round()}% completed';
    });
  }


  // Show the complete road route when it is available.
  void fitMapToRoute() {
    if (!mapReady) return;

    if (roadRoutePoints.length >= 2) {
      mapController.fitCamera(
        CameraFit.bounds(
          bounds: LatLngBounds.fromPoints(roadRoutePoints),
          padding: const EdgeInsets.all(40),
        ),
      );
    } else {
      mapController.move(vehicleLocation, 10);
    }
  }

  // --------------------------------------------------
  // FETCH VEHICLE DATA FROM NODE.JS BACKEND
  // --------------------------------------------------

  Future<void> fetchVehicleData() async {
    try {
      debugPrint('Connecting to: $backendUrl');

      final response = await http
          .get(Uri.parse(backendUrl))
          .timeout(const Duration(seconds: 10));

      debugPrint('Status code: ${response.statusCode}');
      debugPrint('Response: ${response.body}');

      if (!mounted) return;

      if (response.statusCode != 200) {
        setState(() {
          connectionStatus = 'Server error: ${response.statusCode}';
        });
        return;
      }

      final decodedData = jsonDecode(response.body);

      if (decodedData is! List || decodedData.isEmpty) {
        setState(() {
          connectionStatus = 'Connected';
          vehicleStatus = 'No vehicle data available';
          vehicleId = 'None';
          eta = 'Unavailable';
          speed = 'Unavailable';
        });
        return;
      }

      // Find a vehicle traveling in the passenger's selected direction.
      final matchingVehicles = decodedData.where((item) {
        if (item is! Map<String, dynamic>) return false;

        return item['direction']?.toString() == selectedDirection;
      }).toList();

      if (matchingVehicles.isEmpty) {
        setState(() {
          connectionStatus = 'Connected';
          vehicleId = 'None';
          vehicleStatus = 'No vehicle traveling in this direction';
          eta = 'Unavailable';
          speed = 'Unavailable';
          capacityStatus = 'unknown';
          lastUpdated = 'Unavailable';
        });
        return;
      }

      final vehicle = matchingVehicles.first as Map<String, dynamic>;

      final latitude = double.tryParse(
        vehicle['latitude']?.toString() ?? '',
      );
      final longitude = double.tryParse(
        vehicle['longitude']?.toString() ?? '',
      );

      if (latitude == null || longitude == null) {
        setState(() {
          connectionStatus = 'Connected';
          vehicleStatus = 'Vehicle location unavailable';
        });
        return;
      }

      final newLocation = LatLng(latitude, longitude);

      final gpsTimestamp = DateTime.tryParse(
        vehicle['lastUpdated']?.toString() ?? '',
      );

      final gpsAge = gpsTimestamp == null
          ? null
          : DateTime.now().difference(gpsTimestamp).inSeconds;
          debugPrint('GPS Timestamp: $gpsTimestamp');
          debugPrint('GPS Data Age: $gpsAge seconds');

      setState(() {
        vehicleId = vehicle['vehicleId']?.toString() ?? 'Unknown';
        vehicleStatus = vehicle['status']?.toString() ?? 'Unknown';

        
        final etaSecondsValue = vehicle['etaSeconds'];

        if (etaSecondsValue == null) {
          eta = 'ETA Pending';
        } else {
          final totalSeconds = (etaSecondsValue as num).round();

          final minutes = totalSeconds ~/ 60;
          final seconds = totalSeconds % 60;

          eta = minutes > 0
              ? '$minutes min ${seconds.toString().padLeft(2, '0')} sec'
              : '$seconds sec';
        }


        speed = '${vehicle['speed']?.toString() ?? 'Unknown'} km/h';
        final distanceValue = double.tryParse(
          vehicle['distanceRemaining']?.toString() ?? '',
        );

        distanceRemaining = distanceValue == null
            ? 'Unavailable'
            : '${distanceValue.toStringAsFixed(2)} km';
        capacityStatus =
            vehicle['capacityStatus']?.toString() ?? 'unknown';
        lastUpdated = vehicle['lastUpdated']?.toString() ?? 'Unknown';

        // Check GPS freshness
        if (gpsAge == null) {
          gpsStatus = 'Waiting for GPS';
        } else if (gpsAge <= 15) {
          gpsStatus = 'GPS Active';
        } else {
          gpsStatus = 'GPS Signal Lost';
        }

        connectionStatus = 'Connected';
      });

      registerNotificationSubscription();

      animateVehicleTo(newLocation);
      calculateRouteProgress(newLocation);

      // Keep the map position unchanged while the marker updates.
    } catch (error) {
      if (!mounted) return;

      setState(() {
        connectionStatus = 'Cannot connect to backend';
      });

      debugPrint('Backend error: $error');
    }
  }


  void animateVehicleTo(LatLng newLocation) {
    // Set the initial position without animation.
    if (markerTargetLocation == null) {
      markerStartLocation = newLocation;
      markerTargetLocation = newLocation;

      setState(() {
        vehicleLocation = newLocation;
      });
      return;
    }

    // Stop the previous animation.
    markerAnimationTimer?.cancel();

    markerStartLocation = vehicleLocation;
    markerTargetLocation = newLocation;
    markerAnimationStart = DateTime.now();

    markerAnimationTimer = Timer.periodic(
      const Duration(milliseconds: 50),
      (animationTimer) {
        if (!mounted) {
          animationTimer.cancel();
          return;
        }

        final elapsed =
            DateTime.now().difference(markerAnimationStart!);

        final progress = (elapsed.inMilliseconds /
                markerAnimationDuration.inMilliseconds)
            .clamp(0.0, 1.0)
            .toDouble();

        final start = markerStartLocation!;
        final target = markerTargetLocation!;

        final latitude = start.latitude +
            (target.latitude - start.latitude) * progress;

        final longitude = start.longitude +
            (target.longitude - start.longitude) * progress;

        setState(() {
          vehicleLocation = LatLng(latitude, longitude);
        });

        if (progress >= 1.0) {
          animationTimer.cancel();
          markerAnimationTimer = null;
        }
      },
    );
  }


  @override
  void dispose() {
    timer?.cancel();
    markerAnimationTimer?.cancel();
    fcmTokenRefreshSubscription?.cancel();
    mapController.dispose();
    super.dispose();
  }

  // --------------------------------------------------
  // USER INTERFACE
  // --------------------------------------------------


  Widget buildInfoCard({
    required IconData icon,
    required String title,
    required String value,
    required Color iconColor,
  }) {
    return Card(
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              color: iconColor,
              size: 28,
            ),
            const SizedBox(height: 10),
            Text(
              title,
              style: const TextStyle(
                fontSize: 13,
                color: Colors.grey,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              value,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }


  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(selectedDirection),
        actions: [
          IconButton(
            tooltip: 'Reload road route',
            onPressed: fetchRoadRoute,
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: 'Show full route',
            onPressed: fitMapToRoute,
            icon: const Icon(Icons.fit_screen),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Choose your trip direction',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  value: selectedDirection,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.alt_route),
                    labelText: 'Trip direction',
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: 'Silago Terminal → Sogod Terminal',
                      child: Text('Silago Terminal → Sogod Terminal'),
                    ),
                    DropdownMenuItem(
                      value: 'Sogod Terminal → Silago Terminal',
                      child: Text('Sogod Terminal → Silago Terminal'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value == null || value == selectedDirection) return;

                    setState(() {
                      selectedDirection = value;

                      // Reset passenger selections
                      selectedPickup = null;
                      selectedDestination = null;

                      // Reset route progress
                      routeProgress = 0.0;
                      routeProgressText = 'Waiting for GPS';
                    });

                    fetchRoadRoute();
                  },
                ),
              ],
            ),
          ),

          // MAP SECTION
          Expanded(
            flex: 3,
            child: FlutterMap(
              mapController: mapController,
              options: MapOptions(
                initialCenter: const LatLng(10.4576, 125.0750),
                initialZoom: 10,
                onMapReady: () {
                  mapReady = true;
                  fitMapToRoute();
                },
              ),
              children: [
                TileLayer(
                  urlTemplate:
                      'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.example.smart_transit',
                ),

              

                MarkerLayer(
                  markers: [
                    Marker(
                      point: silagoTerminal,
                      width: 100,
                      height: 75,
                      child: const Column(
                        children: [
                          Icon(
                            Icons.location_on,
                            color: Colors.green,
                            size: 40,
                          ),
                          Text(
                            'Silago',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              backgroundColor: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Marker(
                      point: sogodTerminal,
                      width: 100,
                      height: 75,
                      child: const Column(
                        children: [
                          Icon(
                            Icons.location_on,
                            color: Colors.blue,
                            size: 40,
                          ),
                          Text(
                            'Sogod',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              backgroundColor: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                   // Van marker
                    Marker(
                      point: vehicleLocation,
                      width: 80,
                      height: 80,
                      child: const Icon(
                        Icons.airport_shuttle,
                        color: Colors.red,
                        size: 45,
                      ),
                    ),
                  ],
                ),

                // Route loading/error message shown on top of the map.
                if (isLoadingRoute || roadRoutePoints.isEmpty)
                  Align(
                    alignment: Alignment.topCenter,
                    child: Container(
                      margin: const EdgeInsets.all(12),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.95),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isLoadingRoute) ...[
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Flexible(
                            child: Text(
                              routeMessage,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          if (!isLoadingRoute) ...[
                            const SizedBox(width: 8),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              onPressed: fetchRoadRoute,
                              icon: const Icon(Icons.refresh, size: 20),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // VEHICLE INFORMATION SECTION
          Expanded(
            flex: 2,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Vehicle Information',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 10),

                  DropdownButtonFormField<String>(
                    value: selectedPickup,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Pickup Location',
                      prefixIcon: Icon(
                        Icons.trip_origin,
                        color: Colors.green,
                      ),
                      border: OutlineInputBorder(),
                    ),
                    hint: const Text('Select pickup location'),
                    items: availableStops.map((stop) {
                      return DropdownMenuItem(
                        value: stop,
                        child: Text(stop),
                      );
                    }).toList(),
                    onChanged: (value) {
                      setState(() {
                        selectedPickup = value;
                        selectedDestination = null;
                      });
                    },
                  ),

                  const SizedBox(height: 12),

                  DropdownButtonFormField<String>(
                    value: selectedDestination,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Destination',
                      prefixIcon: Icon(
                        Icons.location_on,
                        color: Colors.red,
                      ),
                      border: OutlineInputBorder(),
                    ),
                    hint: const Text('Select destination'),
                    items: availableDestinations.map((stop) {
                      return DropdownMenuItem(
                        value: stop,
                        child: Text(stop),
                      );
                    }).toList(),
                    onChanged: (value) {
                      setState(() {
                        selectedDestination = value;
                      });

                      // Register notification preferences after destination selection
                      registerNotificationSubscription();
                    },
                  ),

                  const SizedBox(height: 12),

                  const Text('Vehicle Type: Toyota HiAce Van'),
                  Text('Vehicle ID: $vehicleId'),
                  Text('Selected Direction: $selectedDirection'),
                  Text('Vehicle Status: $vehicleStatus'),
                  Card(
                    child: ListTile(
                      leading: Icon(
                        capacityStatus == 'full'
                            ? Icons.people_alt
                            : capacityStatus == 'nearly_full'
                                ? Icons.groups
                                : Icons.event_seat,
                        color: capacityStatus == 'full'
                            ? Colors.red
                            : capacityStatus == 'nearly_full'
                                ? Colors.orange
                                : Colors.green,
                      ),
                      title: const Text('Passenger Capacity'),
                      subtitle: Text(
                        capacityStatus == 'full'
                            ? 'VAN FULL — Please wait for another vehicle'
                            : capacityStatus == 'nearly_full'
                                ? 'Nearly full — Limited seats available'
                                : 'Seats may be available',
                      ),
                    ),
                  ),
                  Text('Connection: $connectionStatus'),
                  
                  const SizedBox(height: 12),


                  Card(
                    elevation: 2,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.route, color: Colors.blue),
                              SizedBox(width: 8),
                              Text(
                                'Route Progress',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),

                          const SizedBox(height: 12),

                          LinearProgressIndicator(
                            value: routeProgress,
                            minHeight: 10,
                            borderRadius: BorderRadius.circular(10),
                            backgroundColor: Colors.grey.shade300,
                            valueColor: const AlwaysStoppedAnimation<Color>(
                              Colors.green,
                            ),
                          ),

                          const SizedBox(height: 8),

                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                selectedDirection.startsWith('Silago')
                                    ? 'Silago'
                                    : 'Sogod',
                              ),
                              Text(
                                routeProgressText,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: Colors.green,
                                ),
                              ),
                              Text(
                                selectedDirection.startsWith('Silago')
                                    ? 'Sogod'
                                    : 'Silago',
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 12),


                  GridView.count(
                    crossAxisCount: 2,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    childAspectRatio: 1.2,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                    children: [
                      buildInfoCard(
                        icon: Icons.access_time,
                        title: 'Estimated Arrival',
                        value: eta,
                        iconColor: Colors.blue,
                      ),

                      buildInfoCard(
                        icon: Icons.speed,
                        title: 'Current Speed',
                        value: speed,
                        iconColor: Colors.orange,
                      ),

                      buildInfoCard(
                        icon: Icons.route,
                        title: 'Distance Remaining',
                        value: distanceRemaining,
                        iconColor: Colors.purple,
                      ),

                      buildInfoCard(
                        icon: gpsStatus == 'GPS Active'
                            ? Icons.gps_fixed
                            : gpsStatus == 'GPS Signal Lost'
                                ? Icons.gps_off
                                : Icons.gps_not_fixed,
                        title: 'GPS Status',
                        value: gpsStatus,
                        iconColor: gpsStatus == 'GPS Active'
                            ? Colors.green
                            : gpsStatus == 'GPS Signal Lost'
                                ? Colors.red
                                : Colors.orange,
                      ),
                    ],
                  ),

                  const SizedBox(height: 12),

                  const SizedBox(height: 5),
                  Text(
                    'Road Route: $routeMessage',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    'Last Updated: $lastUpdated',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
