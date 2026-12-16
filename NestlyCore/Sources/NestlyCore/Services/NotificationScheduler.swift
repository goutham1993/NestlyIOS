import Foundation
import UserNotifications

/// Local notifications for interval reminders and appointments (spec §20).
///
/// iOS limitation: Android re-checked the reminder at fire time. Local notifications can't run code
/// when they fire, so a feed logged by another caregiver while this app is suspended won't push this
/// device's reminder back until the next reschedule (background refresh or next open).
public enum NotificationScheduler {
    public static let reminderPrefix = "reminder-"
    public static let appointmentPrefix = "appointment-"
    public static let appointmentIdKey = "appointment_id"

    private static let appointmentLastSigKey = "appointment_reminder_last_sig"
    private static let appointmentLastFireKey = "appointment_reminder_last_fire"

    private static var center: UNUserNotificationCenter { .current() }
    private static var defaults: UserDefaults { AppConfig.sharedDefaults }

    /// Asks once; returns whether alerts are allowed.
    public static func requestAuthorization() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        case .denied: return false
        default: return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        }
    }

    public static func rescheduleAll(repos: Repositories = .shared, now: EpochMs = nowMs()) async {
        guard sessionWaitOutcome(await repos.backend.probeSession(timeout: 30)) == .SIGNED_IN else { return }
        let pending = await center.pendingNotificationRequests()
        let stale = pending.map(\.identifier).filter { $0.hasPrefix(reminderPrefix) || $0.hasPrefix(appointmentPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: stale)

        if let reminders = try? await repos.reminders.fetchMine() {
            for reminder in reminders where reminder.enabled {
                let latest: ActivityEntity?
                if reminder.kind == .FEED, let profileId = reminder.profileId {
                    latest = try? await repos.activities.latestFeedForSchedule(familyId: reminder.familyId, profileId: profileId)
                } else {
                    latest = try? await repos.activities.latestOf(
                        familyId: reminder.familyId, profileId: reminder.profileId, ReminderLogic.typesFor(reminder.kind)
                    )
                }
                guard let fire = ReminderLogic.nextFireMs(latest?.startTime, reminder.intervalMinutes, now: now) else { continue }
                let label = ReminderLogic.label(reminder.kind)
                await add(
                    id: reminderPrefix + reminder.id,
                    title: "\(label) reminder",
                    body: "Time to log the next \(label.lowercased()).",
                    fireMs: fire, now: now
                )
            }
        }
        if let appointments = try? await repos.appointments.upcomingWithReminders(now: now) {
            for appointment in appointments { await schedule(appointment, now: now) }
        }
    }

    public static func schedule(_ appointment: AppointmentEntity, now: EpochMs = nowMs()) async {
        cancelPending(appointmentId: appointment.id)
        guard appointment.startsAt > now - 5 * 60_000,
              let fire = AppointmentReminderLogic.fireAtMs(appointment.startsAt, appointment.reminderLead, now: now) else {
            clearTracking(appointmentId: appointment.id)
            return
        }
        let sig = AppointmentReminderLogic.reminderSignature(startsAt: appointment.startsAt, lead: appointment.reminderLead)
        // One-shot: once this reminder config has already been scheduled for a time that passed,
        // don't catch-up again on every foreground / background reschedule.
        guard AppointmentReminderLogic.shouldArm(
            signature: sig,
            lastSignature: lastSignature(appointmentId: appointment.id),
            lastFireMs: lastFireMs(appointmentId: appointment.id),
            now: now
        ) else { return }
        await add(
            id: appointmentPrefix + appointment.id,
            title: appointment.title,
            body: appointmentBody(appointment),
            fireMs: fire, now: now,
            userInfo: [appointmentIdKey: appointment.id]
        )
        rememberScheduled(appointmentId: appointment.id, signature: sig, fireMs: fire)
    }

    /// Call when the user sees or taps an appointment reminder so it won't re-arm as a catch-up.
    public static func markAppointmentReminderHandled(_ appointmentId: String) {
        if let sig = lastSignature(appointmentId: appointmentId) {
            rememberScheduled(appointmentId: appointmentId, signature: sig, fireMs: nowMs())
        }
        center.removeDeliveredNotifications(withIdentifiers: [appointmentPrefix + appointmentId])
        cancelPending(appointmentId: appointmentId)
    }

    public static func appointmentBody(_ a: AppointmentEntity, zone: TimeZone = .current) -> String {
        let when = Format.pattern("EEE, MMM d 'at' h:mma", a.startsAt, zone: zone)
            .replacingOccurrences(of: "AM", with: "am").replacingOccurrences(of: "PM", with: "pm")
        return ([when] + [a.doctorName, a.location].compactMap { $0?.trimmedNilIfEmpty }).joined(separator: " · ")
    }

    public static func cancel(appointmentId: String) {
        cancelPending(appointmentId: appointmentId)
        center.removeDeliveredNotifications(withIdentifiers: [appointmentPrefix + appointmentId])
        clearTracking(appointmentId: appointmentId)
    }

    public static func cancelAll() {
        center.removeAllPendingNotificationRequests()
        clearAllTracking()
    }

    private static func cancelPending(appointmentId: String) {
        center.removePendingNotificationRequests(withIdentifiers: [appointmentPrefix + appointmentId])
    }

    private static func lastSignature(appointmentId: String) -> String? {
        (defaults.dictionary(forKey: appointmentLastSigKey) as? [String: String])?[appointmentId]
    }

    private static func lastFireMs(appointmentId: String) -> EpochMs? {
        guard let raw = defaults.dictionary(forKey: appointmentLastFireKey)?[appointmentId] else { return nil }
        if let s = raw as? String, let n = Int64(s) { return n }
        if let n = raw as? Int64 { return n }
        if let n = raw as? Int { return EpochMs(n) }
        if let n = raw as? Double { return EpochMs(n) }
        return nil
    }

    private static func rememberScheduled(appointmentId: String, signature: String, fireMs: EpochMs) {
        var sigs = defaults.dictionary(forKey: appointmentLastSigKey) as? [String: String] ?? [:]
        var fires = defaults.dictionary(forKey: appointmentLastFireKey) ?? [:]
        sigs[appointmentId] = signature
        fires[appointmentId] = String(fireMs)
        defaults.set(sigs, forKey: appointmentLastSigKey)
        defaults.set(fires, forKey: appointmentLastFireKey)
    }

    private static func clearTracking(appointmentId: String) {
        var sigs = defaults.dictionary(forKey: appointmentLastSigKey) as? [String: String] ?? [:]
        var fires = defaults.dictionary(forKey: appointmentLastFireKey) ?? [:]
        sigs.removeValue(forKey: appointmentId)
        fires.removeValue(forKey: appointmentId)
        defaults.set(sigs, forKey: appointmentLastSigKey)
        defaults.set(fires, forKey: appointmentLastFireKey)
    }

    private static func clearAllTracking() {
        defaults.removeObject(forKey: appointmentLastSigKey)
        defaults.removeObject(forKey: appointmentLastFireKey)
    }

    private static func add(id: String, title: String, body: String, fireMs: EpochMs, now: EpochMs, userInfo: [String: String] = [:]) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = userInfo
        let seconds = max(1, Double(fireMs - now) / 1000)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false))
        try? await center.add(request)
    }
}
