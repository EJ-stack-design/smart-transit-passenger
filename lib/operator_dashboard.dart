import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:fl_chart/fl_chart.dart';


class OperatorDashboard extends StatefulWidget {
  final String token;

  const OperatorDashboard({
    super.key,
    required this.token,
  });

  @override
  State<OperatorDashboard> createState() => _OperatorDashboardState();
}

class _OperatorDashboardState extends State<OperatorDashboard> {
  final String backendUrl =
      'http://192.168.1.9:3000';

  Map<String, dynamic>? summary;
  List<dynamic> hourlyDemand = [];

  bool loading = true;
  String? error;

  String capacityStatus = 'available';
  bool updatingCapacity = false;

  @override
  void initState() {
    super.initState();
    fetchDemandData();
  }

  
  Future<void> fetchDemandData() async {
    if (mounted) {
      setState(() {
        loading = true;
        error = null;
      });
    }

    try {
      final headers = {
        'Authorization': 'Bearer ${widget.token}',
      };

      final summaryResponse = await http
          .get(
            Uri.parse('$backendUrl/api/demand/summary'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 10));

      if (summaryResponse.statusCode == 401 ||
          summaryResponse.statusCode == 403) {
        throw Exception(
          'Your operator session is invalid or expired. Please log in again.',
        );
      }

      final hourlyResponse = await http
          .get(
            Uri.parse('$backendUrl/api/demand/by-hour'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 10));

      if (hourlyResponse.statusCode == 401 ||
          hourlyResponse.statusCode == 403) {
        throw Exception(
          'Your operator session is invalid or expired. Please log in again.',
        );
      }

      if (summaryResponse.statusCode != 200 ||
          hourlyResponse.statusCode != 200) {
        throw Exception('Server returned an error.');
      }

      final decodedSummary =
          jsonDecode(summaryResponse.body);
      final decodedHourly =
          jsonDecode(hourlyResponse.body);

      if (decodedSummary is! Map<String, dynamic> ||
          decodedHourly is! List) {
        throw Exception('Invalid demand data received.');
      }

      if (!mounted) return;

      setState(() {
        summary = decodedSummary;
        hourlyDemand = decodedHourly;
        loading = false;
        error = null;
      });
    } catch (e) {
      if (!mounted) return;

      setState(() {
        error = e.toString();
        loading = false;
      });
    }
  }

  
  Future<void> updateCapacityStatus(String status) async {
    if (updatingCapacity) return;

    setState(() {
      updatingCapacity = true;
    });

    try {
      final response = await http
          .patch(
            Uri.parse(
              '$backendUrl/api/vehicles/VAN-001/capacity',
            ),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ${widget.token}',
            },
            body: jsonEncode({'status': status}),
          )
          .timeout(const Duration(seconds: 10));

      if (!mounted) return;

      if (response.statusCode == 200) {
        setState(() {
          capacityStatus = status;
        });

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Van status updated: ${capacityLabel(status)}',
            ),
          ),
        );
      } else {
        String message = 'Could not update van status.';

        try {
          final data = jsonDecode(response.body);
          if (data is Map && data['error'] != null) {
            message = data['error'].toString();
          }
        } catch (_) {}

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(message)),
        );
      }
    } catch (e) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Cannot connect to the server.',
          ),
        ),
      );

      debugPrint('Capacity update error: $e');
    } finally {
      if (mounted) {
        setState(() {
          updatingCapacity = false;
        });
      }
    }
  }

  String capacityLabel(String status) {
    switch (status) {
      case 'nearly_full':
        return 'Nearly Full';
      case 'full':
        return 'Full';
      default:
        return 'Available';
    }
  }


  
  Widget buildCapacityControls() {
    const statuses = [
      'available',
      'nearly_full',
      'full',
    ];

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Van Passenger Capacity',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Update the status so passengers know whether '
              'the van may have seats available.',
            ),
            const SizedBox(height: 12),
            Text(
              'Current status: ${capacityLabel(capacityStatus)}',
              style: const TextStyle(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 12),
            ...statuses.map((status) {
              final selected = capacityStatus == status;

              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: updatingCapacity
                        ? null
                        : () => updateCapacityStatus(status),
                    icon: Icon(
                      status == 'full'
                          ? Icons.people_alt
                          : status == 'nearly_full'
                              ? Icons.groups
                              : Icons.event_seat,
                    ),
                    label: Text(capacityLabel(status)),
                    style: OutlinedButton.styleFrom(
                      backgroundColor: selected
                          ? Colors.blue.withValues(alpha: 0.12)
                          : null,
                    ),
                  ),
                ),
              );
            }),
            if (updatingCapacity)
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(8),
                  child: CircularProgressIndicator(),
                ),
              ),
          ],
        ),
      ),
    );
  }


  Widget statisticCard(
    String title,
    String value,
    IconData icon,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(icon, size: 32),
            const SizedBox(width: 15),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  value,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget buildDemandChart() {
  if (hourlyDemand.isEmpty) {
    return const Center(
      child: Text('No demand data available'),
    );
  }

  return SizedBox(
    height: 300,
    child: BarChart(
      BarChartData(
        alignment: BarChartAlignment.spaceAround,

        barGroups: hourlyDemand.map((item) {
          final hour = int.parse(item['hour'].toString());
          final passengers =
              double.parse(item['total_passengers'].toString());

          return BarChartGroupData(
            x: hour,
            barRods: [
              BarChartRodData(
                toY: passengers,
                width: 18,
                borderRadius: BorderRadius.circular(4),
              ),
            ],
          );
        }).toList(),

        titlesData: FlTitlesData(
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              getTitlesWidget: (value, meta) {
                return Text(
                  '${value.toInt()}:00',
                  style: const TextStyle(fontSize: 10),
                );
              },
            ),
          ),

          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 40,
            ),
          ),

          topTitles: const AxisTitles(
            sideTitles: SideTitles(
              showTitles: false,
            ),
          ),

          rightTitles: const AxisTitles(
            sideTitles: SideTitles(
              showTitles: false,
            ),
          ),
        ),

        borderData: FlBorderData(
          show: false,
        ),

        gridData: const FlGridData(
          show: true,
        ),
      ),
    ),
  );
}

  String formatHour(int hour) {
    if (hour == 0) return '12 AM';
    if (hour == 12) return '12 PM';

    if (hour > 12) {
      return '${hour - 12} PM';
    }

    return '$hour AM';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Fleet Demand Dashboard'),
      ),
      body: loading
          ? const Center(
              child: CircularProgressIndicator(),
            )
          : error != null
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Text(
                        'Failed to load demand data',
                      ),
                      const SizedBox(height: 10),
                      Text(error!),
                      const SizedBox(height: 15),
                      ElevatedButton(
                        onPressed: () {
                          setState(() {
                            loading = true;
                            error = null;
                          });

                          fetchDemandData();
                        },
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                )
              : RefreshIndicator(
                  onRefresh: fetchDemandData,
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      buildCapacityControls(),

                      const SizedBox(height: 20),

                      const Text(
                        'Demand Overview',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.bold,
                        ),
                      ),

                      const SizedBox(height: 15),

                      statisticCard(
                        'Total Passengers',
                        '${summary!['total_passengers'] ?? 0}',
                        Icons.people,
                      ),

                      statisticCard(
                        'Average Passengers',
                        '${summary!['average_passengers'] ?? 0}',
                        Icons.groups,
                      ),

                      statisticCard(
                        'Highest Passenger Count',
                        '${summary!['highest_passenger_count'] ?? 0}',
                        Icons.trending_up,
                      ),

                      statisticCard(
                        'Lowest Passenger Count',
                        '${summary!['lowest_passenger_count'] ?? 0}',
                        Icons.trending_down,
                      ),

                      const SizedBox(height: 25),

                      const Text(
                        'Demand by Hour',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),

                      buildDemandChart(),
                      
                      const SizedBox(height: 20),

                      ...hourlyDemand.map((item) {
                        final hour = item['hour'];
                        final passengers =
                            item['total_passengers'];
                        final average =
                            item['average_passengers'];

                        return Card(
                          child: ListTile(
                            leading: const Icon(
                              Icons.access_time,
                            ),
                            title: Text(
                              formatHour(
                                int.parse(hour.toString()),
                              ),
                            ),
                            subtitle: Text(
                              'Total: $passengers passengers',
                            ),
                            trailing: Text(
                              'Avg: $average',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        );
                      }),
                    ],
                  ),
                ),
    );
  }
}