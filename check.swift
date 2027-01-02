// Проверка правил заряда перед сборкой (запускается на GitHub, в приложение не входит)
@main
enum Check {
    static func run(_ a: [Int]) -> [Int] {
        var last = 0, out: [Int] = []
        for p in a { let r = Charge.next(p, last: last); last = r.last; if r.warn { out.append(p) } }
        return out
    }
    static func packet(_ b4: UInt8, _ b6: UInt8) -> [UInt8] { [0xA0, 0, 0, 0, b4, 0, b6] }
    static func main() {
        precondition(run(Array((1...100).reversed())) == [20, 15, 10, 5], "каждый порог один раз")
        precondition(run([21, 20, 20, 19, 20, 16, 15]) == [20, 15], "без повторов")
        precondition(run([22, 13, 4]) == [13, 4], "пропущенные пороги")
        precondition(run([5, 80, 21, 20]) == [5, 20], "после зарядки заново")
        precondition(run([5, 18, 16, 15, 10]) == [5, 15, 10], "после неполной зарядки")
        precondition(run([20, 24, 20, 25, 20]) == [20, 20], "колебания")
        precondition(Charge.percent(packet(77, 77)) == 77)
        precondition(Charge.percent(packet(2, 0)) == 50)
        precondition(Charge.percent(packet(0, 0)) == nil)
        precondition(Charge.percent([0xA1, 0, 0, 1, 0, 0, 20]) == nil)
        print("Правила заряда: ok")
    }
}
