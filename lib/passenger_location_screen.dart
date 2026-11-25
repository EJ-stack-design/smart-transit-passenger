import 'dart:io';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;

class PassengerLocationScreen extends StatefulWidget {
  const PassengerLocationScreen({super.key});

  @override
  State<PassengerLocationScreen> createState() =>
      _PassengerLocationScreenState();
}

class _PassengerLocationScreenState
    extends State<PassengerLocationScreen> {
  // Verify that this is your computer's current IPv4 address.
  static const String baseUrl = 'https://smart-transit-backend.onrender.com';

  String? passengerToken;
  StreamSubscription<Position>? positionSubscription;

  bool sharing = false;
  bool loading = false;
  String statusMessage = 'Location sharing is off.';

  Future<void> startSharing() async {
    if (loading || sharing) return;

    String? newToken;

    setState(() {
      loading = true;
      statusMessage = 'Checking location permission...';
    });

    try {
      final serviceEnabled =
          await Geolocator.isLocationServiceEnabled();

      if (!serviceEnabled) {
        throw Exception(
          'Location services are off. Turn on GPS and try again.',
        );
      }

      LocationPermission permission =
          await Geolocator.checkPermission();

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

      // Create a passenger session after the passenger opts in.
      final sessionResponse = await http
          .post(
            Uri.parse('$baseUrl/api/passengers/session'),
            headers: {'Content-Type': 'application/json'},
          )
          .timeout(const Duration(seconds: 10));

      if (sessionResponse.statusCode != 201) {
        throw Exception(
          'Server could not create a passenger session '
          '(HTTP ${sessionResponse.statusCode}).',
        );
      }

      final sessionData = jsonDecode(sessionResponse.body);

      if (sessionData is! Map ||
          sessionData['token'] is! String ||
          (sessionData['token'] as String).isEmpty) {
        throw Exception('The server returned an invalid session.');
      }

      newToken = sessionData['token'] as String;

      const settings = LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 5,
        timeLimit: Duration(seconds: 20),
      );

      if (!mounted) return;

      setState(() {
        statusMessage = 'Getting your GPS location...';
      });

      final initialPosition =
          await Geolocator.getCurrentPosition(
        locationSettings: settings,
      );

      if (!mounted) return;

      setState(() {
        statusMessage = 'Sending your location to the server...';
      });

      await sendLocation(initialPosition, newToken);

      // Start listening only after the first update succeeds.
      passengerToken = newToken;

      positionSubscription = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 5,
        ),
      ).listen(
        (position) async {
          final token = passengerToken;
          if (token == null || !mounted) return;

          try {
            await sendLocation(position, token);

            if (mounted) {
              setState(() {
                statusMessage =
                    'Your location is being shared.';
              });
            }
          } catch (e) {
            if (mounted) {
              setState(() {
                statusMessage =
                    'Location update failed: ${friendlyError(e)}';
              });
            }
          }
        },
        onError: (Object error) {
          if (mounted) {
            setState(() {
              statusMessage =
                  'GPS update error: ${friendlyError(error)}';
            });
          }
        },
      );

      if (mounted) {
        setState(() {
          sharing = true;
          statusMessage = 'Your location is being shared.';
        });
      }
    } catch (e) {
      // Remove the server-side session if setup failed.
      if (newToken != null) {
        try {
          await http
              .delete(
                Uri.parse('$baseUrl/api/passengers/location'),
                headers: {
                  'Authorization': 'Bearer $newToken',
                },
              )
              .timeout(const Duration(seconds: 5));
        } catch (_) {
          // The server may be unreachable; report the original error.
        }
      }

      passengerToken = null;

      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage = friendlyError(e);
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

  Future<void> sendLocation(
    Position position,
    String token,
  ) async {
    final response = await http
        .post(
          Uri.parse('$baseUrl/api/passengers/location'),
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
        'Passenger session expired. Enable sharing again.',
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
        // Response was not JSON.
      }

      throw Exception(
        serverMessage.isNotEmpty
            ? '$serverMessage (HTTP ${response.statusCode})'
            : 'Location update rejected (HTTP ${response.statusCode}).',
      );
    }
  }

  String friendlyError(Object error) {
    final message = error.toString()
        .replaceFirst('Exception: ', '');

    if (error is TimeoutException) {
      return 'Request timed out. Check GPS and your network.';
    }

    if (error is SocketException) {
      return 'Cannot reach the server. Check the IP address, '
          'Wi-Fi, and Windows Firewall.';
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
      return 'Cannot reach the server. Verify your computer IP '
          'and make sure node server.js is running.';
    }

    if (message.contains('TimeoutException') ||
        message.contains('Timeout')) {
      return 'Timed out waiting for GPS or the server. '
          'Check your connection and try again.';
    }

    if (message.contains('Location services are disabled')) {
      return 'Turn on your phone location services.';
    }

    return message;
  }

  Future<void> stopSharing() async {
    if (loading) return;

    setState(() {
      loading = true;
      statusMessage = 'Stopping location sharing...';
    });

    await positionSubscription?.cancel();
    positionSubscription = null;

    final token = passengerToken;

    try {
      if (token != null) {
        final response = await http
            .delete(
              Uri.parse('$baseUrl/api/passengers/location'),
              headers: {
                'Authorization': 'Bearer $token',
              },
            )
            .timeout(const Duration(seconds: 10));

        if (response.statusCode != 200) {
          throw Exception(
            'Server could not confirm location removal '
            '(HTTP ${response.statusCode}).',
          );
        }
      }

      passengerToken = null;

      if (mounted) {
        setState(() {
          sharing = false;
          statusMessage = 'Location sharing is off.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          // Keep the token so the passenger can retry stopping.
          statusMessage =
              'Could not confirm sharing stopped: ${friendlyError(e)}';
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

  @override
  void dispose() {
    positionSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Passenger Location Sharing'),
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                sharing
                    ? Icons.location_on
                    : Icons.location_off,
                size: 80,
                color: sharing ? Colors.green : Colors.grey,
              ),
              const SizedBox(height: 20),
              Text(
                sharing ? 'Sharing Enabled' : 'Sharing Disabled',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 12),
              Text(
                statusMessage,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              if (!sharing)
                FilledButton.icon(
                  onPressed: loading
                      ? null
                      : () {
                          debugPrint('ENABLE LOCATION BUTTON TAPPED');
                          startSharing();
                        },
                  icon: const Icon(Icons.my_location),
                  label: const Text('Enable Location Sharing'),
                )
              else
                FilledButton.icon(
                  onPressed: loading ? null : stopSharing,
                  icon: const Icon(Icons.location_off),
                  label: const Text('Stop Sharing'),
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.red,
                  ),
                ),
              if (loading) ...[
                const SizedBox(height: 20),
                const CircularProgressIndicator(),
              ],
              const SizedBox(height: 24),
              const Text(
                'Your location is shared with the authenticated '
                'operator while sharing is enabled. You can stop '
                'sharing at any time.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
