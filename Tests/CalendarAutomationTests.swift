import Foundation

@main
struct CalendarAutomationTests {
    static func main() {
        let origin = Date(timeIntervalSinceReferenceDate: 1000)
        func date(_ seconds: Double) -> Date { origin.addingTimeInterval(seconds) }
        func meeting(_ id: String, _ start: Double, _ end: Double) -> CalendarMeeting {
            CalendarMeeting(key: CalendarMeeting.instanceKey(calendar: "work", event: id, start: date(start)), start: date(start), end: date(end))
        }
        let first = meeting("weekly", 0, 10)
        let overlap = meeting("other", 5, 15)
        let touching = meeting("next", 15, 20)
        let meetings = [first, overlap, touching]
        assert(MeetingSchedule.current(meetings, at: date(-1)).isEmpty)
        assert(MeetingSchedule.current(meetings, at: date(0)) == [first])
        assert(MeetingSchedule.current(meetings, at: date(9)).count == 2)
        assert(MeetingSchedule.current(meetings, at: date(10)) == [overlap])
        assert(MeetingSchedule.current(meetings, at: date(15)) == [touching])
        assert(MeetingSchedule.current(meetings, at: date(20)).isEmpty)
        let stopped = Dictionary(uniqueKeysWithValues: MeetingSchedule.current(meetings, at: date(6)).map { ($0.key, $0.end) })
        assert(MeetingSchedule.eligible(meetings, suppressed: stopped, at: date(9)).isEmpty)
        let later = meeting("later", 8, 18)
        assert(MeetingSchedule.eligible(meetings + [later], suppressed: stopped, at: date(9)) == [later])
        assert(MeetingSchedule.eligible(meetings, suppressed: stopped, at: date(15)) == [touching])
        let recurring = meeting("weekly", 30, 40)
        assert(recurring.key != first.key)
        assert(MeetingSchedule.eligible([recurring], suppressed: stopped, at: date(31)) == [recurring])
        assert(MeetingSchedule.pruned(stopped, at: date(10)).count == 1)
        assert(MeetingSchedule.pruned(stopped, at: date(15)).isEmpty)
        assert(CalendarMeeting.instanceKey(calendar: "a:b", event: "c", start: date(0)) != CalendarMeeting.instanceKey(calendar: "a", event: "b:c", start: date(0)))
        print("Calendar scheduling tests passed")
    }
}
