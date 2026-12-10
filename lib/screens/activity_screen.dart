import 'dart:async';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import '../core/app_colors.dart';
import '../core/app_date_utils.dart';
import '../core/app_text_styles.dart';
import '../core/attendee_service.dart';
import '../core/user_profile_service.dart';

/// Data model representing a Supabase Event.
class SupabaseEvent {
  final String id;
  final String eventName;
  final String location;
  final String date;
  final String startTime;
  final String endTime;
  final String category;
  final bool morningIn;
  final bool morningOut;
  final bool afternoonIn;
  final bool afternoonOut;
  final String? googleFormsLink;
  final bool isCompulsory;
  final bool providePoints;
  final int pointsAwarded;
  final bool isVoid;

  const SupabaseEvent({
    required this.id,
    required this.eventName,
    required this.location,
    required this.date,
    required this.startTime,
    required this.endTime,
    required this.category,
    required this.morningIn,
    required this.morningOut,
    required this.afternoonIn,
    required this.afternoonOut,
    this.googleFormsLink,
    required this.isCompulsory,
    required this.providePoints,
    required this.pointsAwarded,
    this.isVoid = false,
  });

  factory SupabaseEvent.fromJson(Map<String, dynamic> json) {
    int parsePoints(dynamic val) {
      if (val == null) return 0;
      if (val is num) return val.toInt();
      if (val is String) return int.tryParse(val) ?? double.tryParse(val)?.toInt() ?? 0;
      return 0;
    }

    bool parseBool(dynamic val) {
      if (val == null) return false;
      if (val is bool) return val;
      if (val is num) return val == 1;
      if (val is String) return val.toLowerCase() == 'true' || val == '1';
      return false;
    }

    return SupabaseEvent(
      id: json['id'] as String,
      eventName: json['eventName'] as String? ?? '',
      location: json['location'] as String? ?? '',
      date: json['date'] as String? ?? '',
      startTime: json['startTime'] as String? ?? '',
      endTime: json['endTime'] as String? ?? '',
      category: json['category'] as String? ?? 'Other',
      morningIn: parseBool(json['morningIn']),
      morningOut: parseBool(json['morningOut']),
      afternoonIn: parseBool(json['afternoonIn']),
      afternoonOut: parseBool(json['afternoonOut']),
      googleFormsLink: json['googleFormsLink'] as String?,
      isCompulsory: parseBool(json['isCompulsory'] ?? json['is_compulsory']),
      providePoints: parseBool(json['providePoints'] ?? json['provide_points']),
      pointsAwarded: parsePoints(json['pointsAwarded'] ?? json['points_awarded']),
      isVoid: parseBool(json['isVoid'] ?? json['is_void']),
    );
  }
}

/// Activity History screen (tab 2).
/// Shows collapsible category sections. Each expanded section lists
/// attendance events with dynamic AM and PM time-in / time-out indicator boxes.
/// Boxes show a checkmark if the current user has that boolean true in attendees.
class ActivityScreen extends StatefulWidget {
  const ActivityScreen({super.key, this.isActive = false});
  final bool isActive;

  @override
  State<ActivityScreen> createState() => _ActivityScreenState();
}

class _ActivityScreenState extends State<ActivityScreen> {
  // Track which section categories are expanded
  final Map<String, bool> _expanded = {};
  List<SupabaseEvent> _events = [];
  Map<String, String?> _ratingFeedbacks = {};
  bool _isLoading = true;
  String? _error;

  int _lastEventsVersion = -1;

  @override
  void initState() {
    super.initState();
    _syncFromCacheOrFetch();
    // Rebuild and refresh when attendee check-in or events change via central AttendeeService
    AttendeeService().addListener(_onAttendeeUpdate);
  }

  @override
  void didUpdateWidget(covariant ActivityScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      _expandAllCategories();
    }
  }

  void _expandAllCategories() {
    setState(() {
      final categories = _getCategories(_events);
      for (final category in categories) {
        _expanded[category] = true;
      }
    });
  }

  @override
  void dispose() {
    AttendeeService().removeListener(_onAttendeeUpdate);
    super.dispose();
  }

  void _onAttendeeUpdate() {
    final service = AttendeeService();
    if (service.eventsVersion != _lastEventsVersion) {
      _syncFromCacheOrFetch();
    } else if (mounted) {
      setState(() {});
    }
  }

  void _syncFromCacheOrFetch() {
    final service = AttendeeService();
    if (service.cachedEvents.isNotEmpty) {
      _lastEventsVersion = service.eventsVersion;
      final fetchedEvents = service.cachedEvents
          .map((json) => SupabaseEvent.fromJson(Map<String, dynamic>.from(json as Map)))
          .toList();
      if (!mounted) return;
      setState(() {
        _events = fetchedEvents;
        _ratingFeedbacks = Map<String, String?>.from(service.ratingFeedbacks);
        _isLoading = false;
        _error = null;
        final categories = _getCategories(fetchedEvents);
        for (final category in categories) {
          _expanded.putIfAbsent(category, () => true);
        }
      });
      return;
    }
    _fetchEvents();
  }

  // ── Data fetching ─────────────────────────────────────────────────────────

  Future<void> _fetchEvents() async {
    try {
      if (!_isLoading) {
        setState(() => _isLoading = true);
      }

      final response = await Supabase.instance.client
          .from('events')
          .select()
          .order('created_at', ascending: false);

      final List<dynamic> data = response as List<dynamic>;
      final fetchedEvents = data
          .map((json) => SupabaseEvent.fromJson(json))
          .toList();

      // Fetch student's ratings to know which events they've rated
      final userEmail = UserProfileService().email;
      Map<String, String?> ratingFeedbacks = {};
      try {
        final ratingsData = await Supabase.instance.client
            .from('event_ratings')
            .select('event_id, feedback_text')
            .eq('student_email', userEmail);

        final List<dynamic> ratingsList = ratingsData as List<dynamic>;
        for (final r in ratingsList) {
          ratingFeedbacks[r['event_id'].toString()] = r['feedback_text'] as String?;
        }
      } catch (_) {
        // If table doesn't exist yet, default to empty map
      }

      if (!mounted) return;
      setState(() {
        _events = fetchedEvents;
        _ratingFeedbacks = ratingFeedbacks;
        _isLoading = false;
        _error = null;

        // Auto-expand all categories on load
        final categories = _getCategories(fetchedEvents);
        for (final category in categories) {
          _expanded[category] = true;
        }
      });
    } catch (e) {
      if (!mounted) return;
      debugPrint('Failed to load activities: $e');
      setState(() {
        _error = 'Unable to load activities. Please check your connection and try again.';
        _isLoading = false;
      });
    }
  }

  Future<void> _markGFormsAnswered(String eventId, String url) async {
    try {
      await launchUrl(Uri.parse(url));

      final userEmail = UserProfileService().email;
      final userName = UserProfileService().name;
      if (userEmail.isNotEmpty) {
        // First check if there is an existing rating for this user & event
        final existing = await Supabase.instance.client
            .from('event_ratings')
            .select('rating, feedback_text')
            .eq('event_id', eventId)
            .eq('student_email', userEmail)
            .maybeSingle();

        final ratingData = existing;

        await Supabase.instance.client
            .from('event_ratings')
            .upsert({
              'event_id': eventId,
              'student_name': userName.isEmpty ? 'Anonymous' : userName,
              'student_email': userEmail,
              'rating': ratingData != null ? ratingData['rating'] as int? ?? 0 : 0,
              'feedback_text': ratingData != null ? ratingData['feedback_text'] as String? ?? '' : '',
              'answered_gforms': true,
            });
        
        // Refresh central feedback cache & view
        await AttendeeService().refreshCompletedFeedback();
        await _fetchEvents();
      }
    } catch (e) {
      debugPrint('Error marking GForms as answered: $e');
    }
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  List<String> _getCategories(List<SupabaseEvent> events) {
    final unique = events.map((e) => e.category).toSet().toList();

    // Preserve a canonical ordering, then fall back to alphabetical
    final order = [
      'First Semester',
      'Second Semester',
      'UBDays 2026',
      'Other Events',
    ];
    unique.sort((a, b) {
      final indexA = order.indexOf(a);
      final indexB = order.indexOf(b);
      if (indexA != -1 && indexB != -1) return indexA.compareTo(indexB);
      if (indexA != -1) return -1;
      if (indexB != -1) return 1;
      return a.compareTo(b);
    });
    return unique;
  }

  void _toggle(String category) {
    setState(() => _expanded[category] = !(_expanded[category] ?? false));
  }


  DateTime? _parseFallbackDate(String dateStr) {
    try {
      return DateTime.parse(dateStr);
    } catch (_) {
      try {
        final cleaned = dateStr.replaceAll(',', '');
        final parts = cleaned.split(' ');
        if (parts.length == 3) {
          final monthStr = parts[0];
          final dayStr = parts[1];
          final yearStr = parts[2];

          const months = [
            'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
            'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
          ];
          final monthIndex = months.indexOf(monthStr);
          if (monthIndex != -1) {
            final month = monthIndex + 1;
            final day = int.parse(dayStr);
            final year = int.parse(yearStr);
            return DateTime(year, month, day);
          }
        }
      } catch (_) {}
    }
    return null;
  }

  bool _isEventFinished(SupabaseEvent event) {
    try {
      final datePart = _parseFallbackDate(event.date);
      if (datePart == null) return false;

      final timeParts = event.endTime.split(':');
      if (timeParts.length >= 2) {
        int hour = int.parse(timeParts[0].trim());
        final minutePart = timeParts[1].toLowerCase();
        int minute = int.parse(RegExp(r'\d+').stringMatch(minutePart) ?? '0');
        if (minutePart.contains('pm') && hour < 12) {
          hour += 12;
        } else if (minutePart.contains('am') && hour == 12) {
          hour = 0;
        }
        final eventEnd = DateTime(
          datePart.year,
          datePart.month,
          datePart.day,
          hour,
          minute,
        );
        return DateTime.now().isAfter(eventEnd);
      }
      final today = DateTime.now();
      final todayDate = DateTime(today.year, today.month, today.day);
      final compareDate = DateTime(datePart.year, datePart.month, datePart.day);
      return todayDate.isAfter(compareDate) ||
          todayDate.isAtSameMomentAs(compareDate);
    } catch (_) {
      return false;
    }
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);

    return Container(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Header ──────────────────────────────────────────────────────
          Padding(
            padding: EdgeInsets.fromLTRB(20, mq.padding.top + 20, 20, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 2),
                      Text(
                        'Activity History',
                        style: AppTextStyles.welcomeName,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${AttendeeService().attendeesByEvent.length} events attended',
                        style: AppTextStyles.activitySubtitle.copyWith(
                          fontSize: 12,
                          color: AppColors.oceanicNoir.withAlpha(180),
                        ),
                      ),
                    ],
                  ),
                ),
                Image.asset(
                  'assets/lifeBadge.png',
                  height: 42,
                  fit: BoxFit.contain,
                ),
              ],
            ),
          ),

          // ── Loading, Error, or Accordion list ──────────────────────────
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.nocturnalExpedition),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.error_outline_rounded,
                color: Colors.redAccent,
                size: 48,
              ),
              const SizedBox(height: 12),
              Text(
                'Failed to load activities',
                style: AppTextStyles.activityTitle.copyWith(fontSize: 16),
              ),
              const SizedBox(height: 6),
              Text(
                _error!,
                style: AppTextStyles.activitySubtitle,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: _fetchEvents,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Try Again'),
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size(140, 44),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_events.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.event_busy_rounded, size: 72, color: AppColors.mysticMint),
              const SizedBox(height: 16),
              Text('No activity to show yet', style: AppTextStyles.sectionTitle),
              const SizedBox(height: 6),
              Text(
                'Your attendance history will appear here\nonce events have been tracked.',
                textAlign: TextAlign.center,
                style: AppTextStyles.activitySubtitle,
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: _fetchEvents,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Refresh'),
                style: ElevatedButton.styleFrom(minimumSize: const Size(140, 44)),
              ),
            ],
          ),
        ),
      );
    }

    final categories = _getCategories(_events);

    return RefreshIndicator(
      onRefresh: _fetchEvents,
      color: AppColors.nocturnalExpedition,
      child: ListView.builder(
        padding: EdgeInsets.fromLTRB(16, 8, 16, 104.0 + MediaQuery.of(context).padding.bottom),
        itemCount: categories.length,
        itemBuilder: (context, index) {
          final category = categories[index];
          final categoryEvents = _events
              .where((e) => e.category == category)
              .toList();
          return _buildSection(category, categoryEvents);
        },
      ),
    );
  }

  Widget _buildSection(String category, List<SupabaseEvent> categoryEvents) {
    final isExpanded = _expanded[category] ?? false;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        children: [
          // ── Section header ─────────────────────────────────────────────
          GestureDetector(
            onTap: () => _toggle(category),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [AppColors.nocturnalExpedition, AppColors.oceanicNoir],
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                ),
                borderRadius: isExpanded
                    ? const BorderRadius.vertical(top: Radius.circular(14))
                    : BorderRadius.circular(14),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.nocturnalExpedition.withAlpha(40),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Text(
                    category,
                    style: const TextStyle(
                      fontFamily: 'Figtree',
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.white.withAlpha(25),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '${categoryEvents.length} ${categoryEvents.length == 1 ? "event" : "events"}',
                      style: const TextStyle(
                        fontFamily: 'Figtree',
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Colors.white70,
                      ),
                    ),
                  ),
                  const Spacer(),
                  Transform.rotate(
                    angle: isExpanded ? 0.0 : -3.14159,
                    child: const Icon(
                      Icons.keyboard_arrow_up_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ],
              ),
            ),
          ),

          if (isExpanded)
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border.all(color: AppColors.mysticMint, width: 1),
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(14),
                ),
              ),
              child: categoryEvents.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(20.0),
                      child: Text(
                        'No events in this category',
                        style: AppTextStyles.activitySubtitle,
                      ),
                    )
                  : Column(
                      children: List.generate(categoryEvents.length, (j) {
                        final item = categoryEvents[j];
                        final isLast = j == categoryEvents.length - 1;
                        return Column(
                          children: [
                            _buildAttendanceRow(item),
                            if (!isLast)
                              const Divider(
                                height: 1,
                                indent: 16,
                                endIndent: 16,
                                color: Color(0xFFEEF0EF),
                              ),
                          ],
                        );
                      }),
                    ),
            ),
        ],
      ),
    );
  }

  Widget _buildCompulsoryBadge(bool isCompulsory, {bool isVoid = false}) {
    if (isVoid) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.red.shade100,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: Colors.red.shade300,
            width: 0.8,
          ),
        ),
        child: Text(
          'Voided',
          style: TextStyle(
            fontFamily: 'Figtree',
            fontSize: 9,
            fontWeight: FontWeight.w700,
            color: Colors.red.shade800,
          ),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: isCompulsory ? Colors.red.shade50 : Colors.grey.shade100,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: isCompulsory ? Colors.red.shade200 : Colors.grey.shade300,
          width: 0.8,
        ),
      ),
      child: Text(
        isCompulsory ? 'Compulsory' : 'Voluntary',
        style: TextStyle(
          fontFamily: 'Figtree',
          fontSize: 9,
          fontWeight: FontWeight.w700,
          color: isCompulsory ? Colors.red.shade700 : Colors.grey.shade700,
        ),
      ),
    );
  }

  Widget _buildTorchbearerBadge(int points) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.amber.shade50,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: Colors.amber.shade200,
          width: 0.8,
        ),
      ),
      child: Text(
        '+$points pts',
        style: TextStyle(
          fontFamily: 'Figtree',
          fontSize: 9,
          fontWeight: FontWeight.w700,
          color: Colors.amber.shade800,
        ),
      ),
    );
  }

  Widget _buildFeedbackBadgeInline(bool hasCheck, bool hasRated, bool isFeedbackDone) {
    if (!hasCheck) return const SizedBox.shrink();

    String label;
    Color color;
    if (isFeedbackDone) {
      label = 'Rated & Feedback Done';
      color = const Color(0xFF27AE60);
    } else if (hasRated) {
      label = 'Rated (Needs Feedback Text)';
      color = const Color(0xFFF2C94C);
    } else {
      label = 'Feedback Pending';
      color = Colors.grey.shade500;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withAlpha(25),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withAlpha(80), width: 0.8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: 'Figtree',
          fontSize: 9,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  Widget _buildAttendanceRow(SupabaseEvent item) {
    // Event booleans: whether the event has AM/PM slots at all
    final hasAm = item.morningIn || item.morningOut;
    final hasPm = item.afternoonIn || item.afternoonOut;

    // Attendee booleans: whether THIS user has checked in/out
    final attendee = AttendeeService().recordFor(item.id);

    final isFinished = _isEventFinished(item);
    final datePart = _parseFallbackDate(item.date);
    final isToday = datePart != null &&
        DateTime.now().year == datePart.year &&
        DateTime.now().month == datePart.month &&
        DateTime.now().day == datePart.day;
    final hasCheck =
        attendee != null &&
        (attendee.morningIn ||
            attendee.morningOut ||
            attendee.afternoonIn ||
            attendee.afternoonOut);
    final hasRated = _ratingFeedbacks.containsKey(item.id);
    final feedbackText = _ratingFeedbacks[item.id];
    final isFeedbackDone = hasRated && feedbackText != null && feedbackText.trim().isNotEmpty;
    final showHelpButton = (isFinished || isToday) && hasCheck;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Event name + date
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(item.eventName, style: AppTextStyles.activityTitle),
                    const SizedBox(height: 2),
                    Text(
                      AppDateUtils.formatDate(item.date),
                      style: AppTextStyles.activitySubtitle.copyWith(
                        color: AppColors.nocturnalExpedition,
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _buildCompulsoryBadge(item.isCompulsory, isVoid: item.isVoid),
                        if (item.providePoints && item.pointsAwarded > 0)
                          _buildTorchbearerBadge(item.pointsAwarded),
                        _buildFeedbackBadgeInline(hasCheck, hasRated, isFeedbackDone),
                      ],
                    ),
                  ],
                ),
              ),

              // AM / PM time-in & time-out indicator boxes
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (hasAm)
                    _buildTimePair(
                      'AM',
                      showIn: item.morningIn,
                      showOut: item.morningOut,
                      inChecked: attendee?.morningIn ?? false,
                      outChecked: attendee?.morningOut ?? false,
                    ),
                  if (hasAm && hasPm) const SizedBox(height: 4),
                  if (hasPm)
                    _buildTimePair(
                      'PM',
                      showIn: item.afternoonIn,
                      showOut: item.afternoonOut,
                      inChecked: attendee?.afternoonIn ?? false,
                      outChecked: attendee?.afternoonOut ?? false,
                    ),
                ],
              ),
            ],
          ),
          if (showHelpButton) ...[
            const SizedBox(height: 8),
            if (!isFeedbackDone)
              Row(
                children: [
                  Expanded(
                    child: TextButton.icon(
                      onPressed: () => _showRatingModal(item),
                      icon: const Icon(
                        Icons.star_border_rounded,
                        size: 16,
                        color: AppColors.oceanicNoir,
                      ),
                      label: const Text(
                        'Rate this event!',
                        style: TextStyle(
                          fontFamily: 'Figtree',
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: AppColors.oceanicNoir,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        backgroundColor: AppColors.mysticMint.withAlpha(40),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(6),
                          side: const BorderSide(
                            color: AppColors.mysticMint,
                            width: 0.8,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (item.googleFormsLink != null && item.googleFormsLink!.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextButton.icon(
                    onPressed: () => _markGFormsAnswered(
                      item.id,
                      item.googleFormsLink!,
                    ),
                        icon: const Icon(
                          Icons.feedback_outlined,
                          size: 16,
                          color: AppColors.oceanicNoir,
                        ),
                        label: const Text(
                          'Help us Improve',
                          style: TextStyle(
                            fontFamily: 'Figtree',
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: AppColors.oceanicNoir,
                          ),
                        ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        backgroundColor: AppColors.mysticMint.withAlpha(40),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(6),
                          side: const BorderSide(
                            color: AppColors.mysticMint,
                            width: 0.8,
                          ),
                        ),
                      ),
                    ),
                  ),
                  ],
                ],
              )
            else
              if (item.googleFormsLink != null && item.googleFormsLink!.isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => _markGFormsAnswered(
                      item.id,
                      item.googleFormsLink!,
                    ),
                    icon: const Icon(
                      Icons.feedback_outlined,
                      size: 16,
                      color: AppColors.oceanicNoir,
                    ),
                    label: const Text(
                      'Help us Improve',
                      style: TextStyle(
                        fontFamily: 'Figtree',
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AppColors.oceanicNoir,
                      ),
                    ),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      backgroundColor: AppColors.mysticMint.withAlpha(40),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                        side: const BorderSide(
                          color: AppColors.mysticMint,
                          width: 0.8,
                        ),
                      ),
                    ),
                  ),
                ),
          ],
        ],
      ),
    );
  }

  void _showRatingModal(SupabaseEvent event) {
    final userName = UserProfileService().name;
    final userEmail = UserProfileService().email;

    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (context) {
        return Dialog(
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          backgroundColor: Colors.white,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 500,
              maxHeight: MediaQuery.of(context).size.height * 0.85,
            ),
            child: _RatingDialogContent(
              event: event,
              userName: userName,
              userEmail: userEmail,
              onSubmitted: () async {
                final messenger = ScaffoldMessenger.of(context);
                await AttendeeService().refreshCompletedFeedback();
                _fetchEvents();
                if (!mounted) return;
                messenger.showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Thank you for your feedback!',
                      style: TextStyle(
                        fontFamily: 'Figtree',
                        fontSize: 13,
                      ),
                    ),
                    backgroundColor: AppColors.oceanicNoir,
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  Widget _buildTimePair(
    String label, {
    required bool showIn,
    required bool showOut,
    required bool inChecked,
    required bool outChecked,
  }) {
    return Row(
      children: [
        Text(
          label,
          style: const TextStyle(
            fontFamily: 'Figtree',
            fontSize: 10,
            fontWeight: FontWeight.w600,
            color: Color(0xFF5A6E77),
          ),
        ),
        const SizedBox(width: 6),
        if (showIn) _TimeBox(checked: inChecked),
        if (showIn && showOut) const SizedBox(width: 4),
        if (showOut) _TimeBox(checked: outChecked),
      ],
    );
  }
}

class _RatingDialogContent extends StatefulWidget {
  const _RatingDialogContent({
    required this.event,
    required this.userName,
    required this.userEmail,
    required this.onSubmitted,
  });

  final SupabaseEvent event;
  final String userName;
  final String userEmail;
  final VoidCallback onSubmitted;

  @override
  State<_RatingDialogContent> createState() => _RatingDialogContentState();
}

class _RatingDialogContentState extends State<_RatingDialogContent> {
  final TextEditingController _feedbackController = TextEditingController();
  int _selectedRating = 0;
  bool _isLoading = true;
  bool _isSubmitting = false;
  bool _answeredGForms = false;
  bool _ratingExisted = false; // true if user has previously submitted a rating
  String? _modalError;

  @override
  void initState() {
    super.initState();
    _fetchExistingRating();
  }

  @override
  void dispose() {
    _feedbackController.dispose();
    super.dispose();
  }

  Future<void> _fetchExistingRating() async {
    try {
      final data = await Supabase.instance.client
          .from('event_ratings')
          .select('rating, feedback_text, answered_gforms')
          .eq('event_id', widget.event.id)
          .eq('student_email', widget.userEmail)
          .maybeSingle();

      if (!mounted) return;
      setState(() {
        if (data != null) {
          _selectedRating = data['rating'] as int? ?? 0;
          _feedbackController.text = data['feedback_text'] as String? ?? '';
          _answeredGForms = data['answered_gforms'] as bool? ?? false;
          _ratingExisted = true; // pre-existing rating found
        }
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ratingLabels = [
      'Select rating',
      'Poor',
      'Fair',
      'Good',
      'Very Good',
      'Excellent',
    ];

    return Padding(
      padding: const EdgeInsets.all(24.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ── Header (pinned, stays visible above keyboard) ─────────────
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Rate Event',
                style: TextStyle(
                  fontFamily: 'Figtree',
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: AppColors.oceanicNoir,
                ),
              ),
              IconButton(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded, size: 20),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                color: AppColors.nocturnalExpedition.withAlpha(120),
              ),
            ],
          ),
          const SizedBox(height: 12),
          // ── Scrollable form body ────────────────────────────────────
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'How would you rate your experience at "${widget.event.eventName}"?',
                    style: const TextStyle(
                      fontFamily: 'Figtree',
                      fontSize: 13,
                      fontWeight: FontWeight.w400,
                      color: Color(0xFF5A6E77),
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 20),

          if (_isLoading)
            const SizedBox(
              height: 60,
              child: Center(
                child: CircularProgressIndicator(
                  color: AppColors.oceanicNoir,
                  strokeWidth: 3,
                ),
              ),
            )
          else ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(5, (index) {
                final starRating = index + 1;
                final isStarred = starRating <= _selectedRating;
                return GestureDetector(
                  onTap: () {
                    setState(() {
                      _selectedRating = starRating;
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Icon(
                      isStarred ? Icons.star_rounded : Icons.star_border_rounded,
                      size: 40,
                      color: isStarred ? Colors.amber.shade600 : AppColors.mysticMint,
                    ),
                  ),
                );
              }),
            ),
            const SizedBox(height: 12),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 150),
              child: Text(
                ratingLabels[_selectedRating],
                key: ValueKey(_selectedRating),
                style: TextStyle(
                  fontFamily: 'Figtree',
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: _selectedRating > 0 ? AppColors.oceanicNoir : Colors.grey,
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _feedbackController,
              maxLines: 3,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Share your thoughts about this event...',
                hintStyle: const TextStyle(fontFamily: 'Figtree', fontSize: 12, color: Colors.grey),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: AppColors.mysticMint),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: AppColors.oceanicNoir, width: 1.5),
                ),
                contentPadding: const EdgeInsets.all(12),
              ),
            ),
            if (widget.event.googleFormsLink != null && widget.event.googleFormsLink!.isNotEmpty) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () async {
                  await launchUrl(Uri.parse(widget.event.googleFormsLink!));
                  setState(() => _answeredGForms = true);
                },
                icon: const Icon(Icons.open_in_new_rounded, size: 15),
                label: const Text('Open Feedback Form', style: TextStyle(fontFamily: 'Figtree', fontSize: 12)),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: AppColors.mysticMint),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  minimumSize: const Size(double.infinity, 38),
                ),
              ),
            ],
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _isSubmitting ? null : () => Navigator.pop(context),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: AppColors.mysticMint),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    child: const Text(
                      'Cancel',
                      style: TextStyle(
                        fontFamily: 'Figtree',
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppColors.nocturnalExpedition,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    onPressed: (_selectedRating == 0 || _feedbackController.text.trim().isEmpty || _isSubmitting)
                        ? null
                        : () async {
                            final navigator = Navigator.of(context);
                            setState(() {
                              _isSubmitting = true;
                            });
                            try {
                              await Supabase.instance.client
                                  .from('event_ratings')
                                  .upsert({
                                    'event_id': widget.event.id,
                                    'student_name': widget.userName,
                                    'student_email': widget.userEmail,
                                    'rating': _selectedRating,
                                    'feedback_text': _feedbackController.text.trim(),
                                    'answered_gforms': _answeredGForms,
                                  });

                              navigator.pop();
                              if (!mounted) return;
                              widget.onSubmitted();
                            } catch (e) {
                              if (!mounted) return;
                              debugPrint('Failed to submit rating: $e');
                              final errorMsg = e.toString().contains('duplicate')
                                  ? "You've already submitted a rating for this event."
                                  : 'Something went wrong. Please try again.';
                              setState(() {
                                _isSubmitting = false;
                                _modalError = errorMsg;
                              });
                            }
                          },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.oceanicNoir,
                      disabledBackgroundColor: AppColors.oceanicNoir.withAlpha(80),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      elevation: 0,
                    ),
                    child: _isSubmitting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              color: Colors.white,
                              strokeWidth: 2,
                            ),
                          )
                        : Text(
                            // Show 'Update Rating' when editing a pre-existing rating
                            _selectedRating > 0 && _ratingExisted ? 'Update Rating' : 'Submit',
                            style: const TextStyle(
                              fontFamily: 'Figtree',
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                  ),
                ),
              ],
            ),
            if (_modalError != null) ...[
              const SizedBox(height: 12),
              Text(
                _modalError!,
                style: const TextStyle(
                  fontFamily: 'Figtree',
                  fontSize: 11,
                  color: Colors.redAccent,
                ),
                textAlign: TextAlign.center,
              ),
            ], // end if _modalError spread
          ], // end else ...[...] spread
        ], // end inner Column children
        ), // end inner Column
      ), // end SingleChildScrollView
    ), // end Flexible
  ], // end outer Column children
  ), // end outer Column
); // end Padding / return
  }
}

/// A single indicator box that is empty by default and shows a checkmark
/// when [checked] is true.
class _TimeBox extends StatelessWidget {
  const _TimeBox({this.checked = false});
  final bool checked;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      width: 34,
      height: 20,
      decoration: BoxDecoration(
        color: checked ? const Color(0xFF27AE60) : Colors.transparent,
        border: Border.all(
          color: checked ? const Color(0xFF27AE60) : Colors.redAccent.withAlpha(160),
          width: 1.2,
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: checked
          ? const Icon(Icons.check_rounded, color: Colors.white, size: 14)
          : const Icon(Icons.close_rounded, color: Colors.redAccent, size: 14),
    );
  }
}
