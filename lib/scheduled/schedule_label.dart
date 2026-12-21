import 'package:intl/intl.dart';

import '../l10n/l10n.dart';
import 'scheduled_task.dart';

String scheduleLabel(TaskSchedule schedule, AppLocalizations l10n) {
  switch (schedule.kind) {
    case TaskScheduleKind.cron:
      return schedule.cronExpression!;
    case TaskScheduleKind.interval:
      return l10n.gitAutoFetchMinutes(schedule.intervalMinutes!);
    case TaskScheduleKind.calendar:
      final days = schedule.days;
      final locale = l10n.localeName == 'en' ? 'en_US' : l10n.localeName;
      final names = DateFormat.E(locale).dateSymbols.SHORTWEEKDAYS;
      final repeat = days.length == 7
          ? l10n.scheduledDaily
          : days.length == 5 && !days.contains(6) && !days.contains(7)
          ? l10n.scheduledWeekdays
          : [
              for (var day = 1; day <= 7; day++)
                if (days.contains(day)) names[day % 7],
            ].join(', ');
      final time = DateFormat.Hm(locale)
          .format(DateTime.utc(2000, 1, 1, schedule.hour, schedule.minute));
      return '$repeat · $time';
  }
}
