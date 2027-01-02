// Правила предупреждений о заряде: 20, 15, 10 и 5%, каждое один раз, пока браслет не подзарядят.
enum Charge {
    static let steps = [5, 10, 15, 20]

    // Процент из ответа браслета A0: b6, у старых моделей — уровень 0–4 или процент в b4
    static func percent(_ b: [UInt8]) -> Int? {
        guard b.count >= 7, b[0] == 0xA0 else { return nil }
        let p = b[6] > 0 && b[6] <= 100 ? Int(b[6]) : b[4] <= 4 ? Int(b[4]) * 25 : Int(b[4])
        return (1...100).contains(p) ? p : nil
    }

    // last — порог, о котором уже сказали (0 — ещё не говорили). Возвращает новый порог и надо ли предупредить
    static func next(_ pct: Int, last: Int) -> (last: Int, warn: Bool) {
        let step = steps.first { pct <= $0 } ?? 0
        if last > 0 && pct >= last + 5 { return (step, false) }      // подзарядили
        if step > 0 && (last == 0 || step < last) { return (step, true) }
        return (last, false)
    }
}
