import Foundation

@main
struct Tests {
    static func main() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        func d(_ year: Int, _ month: Int, _ day: Int, _ h: Int = 0, _ m: Int = 0, _ s: Int = 0) -> Date {
            cal.date(from: DateComponents(year: year, month: month, day: day, hour: h, minute: m, second: s))!
        }
        var n = 0
        func check(_ statement: @autoclosure () -> Bool, _ title: String) {
            guard statement() else { fatalError(title) }
            print("PASS · \(title)"); n += 1
        }
        let fixtures = [Reminder(message: "A", hour: 8, minute: 10, lead: 4),
                        Reminder(message: "B", hour: 9, minute: 25)]
        let monday = Schedule.queue(Array(fixtures.reversed()), after: d(2026,12,14,7), limit: 2, calendar: cal)
        check(monday.map(\.due) == [d(2026,12,14,8,10), d(2026,12,14,9,25)], "同一天按触发时间排列")
        check(monday.map { $0.reminder.message } == ["A","B"] && monday.first?.fire == d(2026,12,14,8,6),
              "排序保留内容和提前量")
        check(Schedule.queue([], after: d(2026,12,14), calendar: cal).isEmpty, "空列表不产生任何排程")
        let afterFriday = Schedule.queue(fixtures, after: d(2026,12,18,13), limit: 1, calendar: cal)
        check(afterFriday.first?.due == d(2026,12,21,8,10), "工作日自动跨过周末")
        let sunday = Reminder(message: "周日", weekdays: [1], hour: 12)
        check(Schedule.upcoming(sunday, after: d(2026,12,14), limit: 1, calendar: cal).first?.fire == d(2026,12,20,12),
              "每周支持单选周日")
        let daily = Reminder(message: "早点", mode: .daily, hour: 11, lead: 15)
        check(Schedule.upcoming(daily, after: d(2026,12,14,10,45), limit: 1, calendar: cal).first?.fire == d(2026,12,15,10,45),
              "提前 15 分钟且不补发已过的时间")
        let overnight = Reminder(message: "周一", weekdays: [2], hour: 0, minute: 10, lead: 30)
        check(Schedule.upcoming(overnight, after: d(2026,12,20,19), limit: 1, calendar: cal).first?.fire == d(2026,12,20,23,40),
              "周一提醒提前跨到周日")
        let monthly = Reminder(message: "每月一号", mode: .monthly, monthDay: 1, hour: 0, minute: 5, lead: 15)
        let crossYear = Schedule.upcoming(monthly, after: d(2026,12,31,18), limit: 1, calendar: cal).first
        check(crossYear?.fire == d(2026,12,31,23,50) && crossYear?.due == d(2027,1,1,0,5), "月循环提前跨月跨年")
        let end = Reminder(message: "月末", mode: .monthly, monthDay: 31, hour: 9)
        check(Schedule.upcoming(end, after: d(2027,2,1), limit: 1, calendar: cal).first?.due == d(2027,3,31,9),
              "31 日跳过二月")
        let leap = Reminder(message: "29号", mode: .monthly, monthDay: 29, hour: 9)
        check(Schedule.upcoming(leap, after: d(2028,2,1), limit: 1, calendar: cal).first?.due == d(2028,2,29,9), "闰年保留 2 月 29 日")
        check(Schedule.queue([Reminder(message: "不响", enabled: false), Reminder(message: "没有周几", weekdays: [])],
                             after: d(2026,12,14), calendar: cal).isEmpty, "关闭或非法提醒不排程")
        let queue = Schedule.queue(fixtures, after: d(2026,12,14), calendar: cal)
        check(queue.count == 16 && Set(queue.map(\.key)).count == 16, "排程数量受限且编号唯一")
        check((try? JSONDecoder().decode([Reminder].self, from: JSONEncoder().encode(fixtures))) == fixtures, "保存和重读包含星期、提前量与启用状态")
        check(Schedule.queue(fixtures, after: d(2026,12,14), limit: 0, calendar: cal).isEmpty, "零排程上限返回空列表")
        let firstBatch = Schedule.nextBatch(fixtures, after: d(2026,12,14,7), calendar: cal)
        let firstFire = d(2026,12,14,8,6)
        check(firstBatch.count == 1 && firstBatch.first?.fire == firstFire, "只选择最近触发的提醒")
        let nextBatch = Schedule.nextBatch(fixtures, after: firstFire, calendar: cal)
        check(nextBatch.count == 1 && nextBatch.first?.fire == d(2026,12,14,9,25), "触发后滚动到下一条")
        let simultaneous = Reminder(message: "同时", hour: 8, minute: 6)
        let tied = Schedule.nextBatch(fixtures + [simultaneous], after: d(2026,12,14,7), calendar: cal)
        check(tied.count == 2 && tied.allSatisfy { $0.fire == firstFire } &&
              tied.map(\.key) == tied.map(\.key).sorted(), "同一时刻提醒不遗漏且顺序稳定")
        check(Schedule.nextBatch([], after: firstFire, calendar: cal).isEmpty, "无提醒时不占用系统排程")
        print("\(n) tests passed")
    }
}
