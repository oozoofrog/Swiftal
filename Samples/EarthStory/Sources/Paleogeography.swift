import Foundation

extension Relief {
    static let chapters: [(title: String, age: Int)] = [
        ("지구의 시작", 4_540_000_000), ("누나", 1_800_000_000), ("로디니아", 1_000_000_000),
        ("곤드와나", 540_000_000), ("판게아", 300_000_000), ("대서양", 200_000_000),
        ("인도의 북상", 65_000_000), ("빙하기", 80_000)
    ]

    var chapter: Int { Self.chapters.lastIndex { $0.age >= age } ?? 0 }
    var molten: Bool { age >= 4_500_000_000 }
    var snowball: Bool { (635_000_000...700_000_000).contains(age) }
    var illustrative: Bool { age > 540_000_000 }
    var date: String { Self.date(for: age) }
    static func date(for age: Int) -> String {
        guard age != 0 else { return "현재" }
        let hundredMillion = age / 100_000_000
        let tenThousand = (age / 10_000) % 10_000
        let years = age % 10_000
        func grouped(_ value: Int) -> String {
            guard value >= 1000 else { return String(value) }
            if value.isMultiple(of: 1000) { return "\(value / 1000)천" }
            return "\(value / 1000)," + String(String(value).suffix(3))
        }
        var parts = [String]()
        if hundredMillion > 0 { parts.append("\(hundredMillion)억") }
        if tenThousand > 0 { parts.append("\(grouped(tenThousand))만") }
        if years > 0 { parts.append("\(grouped(years))년") }
        return parts.joined(separator: " ") + (years > 0 ? " 전" : " 년 전")
    }

    var kind: String {
        switch age {
        case 0: return "현재 지형"
        case 300_000: return "해안선 추정"
        case ...80_000: return "빙상·지형 복원"
        case ...540_000_000: return "고지형 복원"
        case ...1_800_000_000: return "대륙 경계 추정"
        default: return "상상도"
        }
    }

    var credit: String {
        switch age {
        case 0: return "ETOPO5 · Natural Earth"
        case 300_000: return "Spratt & Lisiecki · PaleoMIST"
        case ...80_000: return "Gowan · PaleoMIST 1.0"
        case ...540_000_000: return "Scotese & Wright · PALEOMAP"
        case ...1_800_000_000: return "Cao 외 · 지형은 상상도"
        default: return "초기 지구를 그린 상상도"
        }
    }

    // PALEOMAP v19o_r1c. Rotate each modern sample location at the age
    // of the displayed DEM. See Tools/paleogeography.py for the calculation.
    // Only the matching story gets a pin, never all modern sites at once.
    func markers(for moment: Moment) -> Markers {
        guard age > 0 else { return .modern }
        if illustrative { return .unlocated }
        switch (Int(moment.age), age) {
        case (550_000_000, 540_000_000): return .reconstructed(Site(16.01, -161.84))
        case (508_000_000, 510_000_000): return .reconstructed(Site(-0.25, -80.61))
        case (390_000_000, 390_000_000): return .reconstructed(Site(-26.81, 1.56))
        case (252_000_000, 250_000_000): return .reconstructed(Site(52.89, 36.70))
        case (150_000_000, 150_000_000): return .reconstructed(Site(40.89, 18.70))
        case (66_000_000, 65_000_000): return .reconstructed(Site(26.40, -70.07))
        case (3_200_000, 5_000_000): return .reconstructed(Site(10.87, 40.25))
        default: return age <= 300_000 ? .local : .unlocated
        }
    }

    struct Guide: Sendable {
        let title, body, region: String
        let center: Site

        init(_ title: String, _ body: String, _ region: String, _ center: Site) {
            self.title = title
            self.body = body
            self.region = region
            self.center = center
        }
    }

    // Camera suggestions are views of the terrain, not point observations.
    var guide: Guide {
        switch age {
        case 4_540_000_000:
            return Guide("뜨거운 행성의 탄생",
                         "작은 천체가 거듭 부딪치며 지구가 자랐어요. 밝은 틈은 뜨겁게 녹은 암석, 어두운 조각은 식어 가는 표면을 상상해 그렸어요.",
                         "뜨거운 암석", Site(18, 24))
        case 4_500_000_000:
            return Guide("거대한 충돌과 마그마",
                         "달이 만들어질 무렵의 충돌은 지구 표면을 다시 녹였을 거예요. 지구본을 돌려 마그마가 밝게 빛나는 곳을 찾아보세요.",
                         "마그마 바다", Site(-15, -68))
        case 4_400_000_000:
            return Guide("바다가 있었을까?",
                         "아주 오래된 지르콘에는 물과 암석이 만난 흔적이 남아 있어요. 식어 가는 지각과 물이 고인 낮은 곳을 상상해 보세요.",
                         "물과 지각", Site(-20, 117))
        case 3_450_000_000:
            return Guide("바다에 흩어진 섬들",
                         "오래 살아남은 암석들은 초기 지각의 작은 조각이에요. 얕은 물가에 미생물이 자리를 잡던 시절의 섬들을 그려 봤어요.",
                         "바위섬", Site(8, -28))
        case 2_330_000_000:
            return Guide("옛 대륙의 씨앗",
                         "오랜 세월 버틴 지각 덩어리들이 오늘날 대륙의 일부가 됐어요. 그때의 해안선은 알기 어려워 이곳의 땅과 바다는 상상으로 채웠어요.",
                         "초기 대륙", Site(-16, 60))
        case 1_350_000_000...:
            return Guide("누나의 퍼즐",
                         "오래된 대륙 조각들이 모여 누나라는 초대륙을 이뤘어요. 여기서는 암석의 자성 등으로 추정한 대륙 경계를 바탕으로 땅과 바다를 그렸어요.",
                         "누나 주변", Site(0, -110))
        case 750_000_000...:
            return Guide("다시 모인 로디니아",
                         "대륙은 모이고 갈라지는 일을 되풀이했어요. 연표를 밀어 로디니아 주변의 땅이 모였다가 바닷길이 열리는 모습을 따라가 보세요.",
                         "로디니아 주변", Site(4, 140))
        case 635_000_000...:
            return Guide("적도 가까이 다가온 얼음",
                         "적도 가까운 곳까지 얼음이 퍼진 시기가 두 차례 있었어요. 푸른 얼음과 흰 대륙으로 빙하기의 한 모습을 상상해 그렸어요.",
                         "적도 부근", Site(6, 165))
        case 541_000_000...:
            return Guide("얼음이 물러난 자리",
                         "거대한 빙하기가 지난 뒤 얕은 바다에 낯선 생물이 등장했어요. 대륙 가장자리를 따라 이어진 밝은 바닷빛을 찾아보세요.",
                         "대륙 가장자리", Site(-18, 94))
        case 445_000_000...:
            return Guide("남쪽의 큰 땅, 곤드와나",
                         "오늘날의 아프리카와 남아메리카, 인도, 남극, 호주가 곤드와나의 일부였어요. 얕은 바다가 지금의 대륙 안쪽까지 덮었던 시기예요.",
                         "곤드와나", Site(-30, 172))
        case 315_000_000...:
            return Guide("바다가 좁아지고 산이 솟다",
                         "대륙이 가까워지며 그 사이의 바다가 좁아졌어요. 지도에서 바닷길이 사라지는 곳과 높이 솟은 땅의 위치를 비교해 보세요.",
                         "대륙의 경계", Site(-23, 20))
        case 205_000_000...:
            return Guide("한 덩어리의 땅, 판게아",
                         "지금의 대서양 한가운데로 가 보세요. 아프리카와 남아메리카 사이를 걸어서 건널 수 있던 시절이에요. 지구 반대편에는 드넓은 바다가 펼쳐져요.",
                         "판게아", Site(2, 9))
        case 135_000_000...:
            return Guide("대서양의 첫 물길",
                         "판게아가 갈라지자 북아메리카와 아프리카 사이로 바다가 들어왔어요. 연표를 오른쪽으로 옮기며 좁은 물길이 얼마나 넓어지는지 보세요.",
                         "중앙 대서양", Site(15, -22))
        case 70_000_000...:
            return Guide("남쪽으로 열린 대서양",
                         "남아메리카와 아프리카 사이의 틈이 벌어져요. 현재 지형과 번갈아 보면서 양쪽 해안선이 얼마나 멀어졌는지 살펴보세요.",
                         "남대서양", Site(-19, -14))
        case 35_000_000...:
            return Guide("인도가 북쪽으로",
                         "인도는 바다를 가로질러 아시아로 다가갔어요. 두 대륙이 만나면서 히말라야가 솟기 시작했죠. 갈색으로 표시된 높은 곳을 따라가 보세요.",
                         "인도와 아시아", Site(13, 74))
        case 5_000_000...:
            return Guide("익숙한 윤곽이 보이나요?",
                         "호주는 남극에서 멀어지고 인도와 아시아의 경계에는 높은 산맥이 자라요. 현재 지형과 번갈아 보며 섬과 바다의 모양을 비교해 보세요.",
                         "인도양", Site(-7, 93))
        case 300_000:
            return Guide("해안선을 바꾼 바닷물",
                         "당시 해수면 추정치에 맞춰 오늘날의 바닷물을 약 43m 낮춰 봤어요. 지역별 지각 변형과 당시 빙상의 높이는 이 그림에 담지 않았어요.",
                         "동아시아 대륙붕", Site(32, 124))
        case 30_000...:
            return Guide("커졌다 작아지는 빙상",
                         "북아메리카를 덮는 흰색은 육지 위에 쌓인 얼음이에요. 얼음이 두꺼워지면 해수면과 얼음 밑의 땅 높이도 변해요.",
                         "북아메리카", Site(58, -95))
        case 15_000...:
            return Guide("걸어서 건너는 베링 해협",
                         "바닷물이 육지의 빙상에 갇혀 해수면이 낮아졌어요. 아시아와 북아메리카를 이었던 넓은 땅, 베링기아를 현재의 해협과 비교해 보세요.",
                         "베링기아", Site(65.8, -169))
        case 1...:
            return Guide("물에 잠기는 순다 대륙붕",
                         "바다가 높아지면서 동남아시아의 넓은 평야가 물에 잠겼어요. 연표를 2만 년 전으로 돌려 섬과 섬 사이에 드러나는 땅을 찾아보세요.",
                         "순다 대륙붕", Site(0, 105))
        default:
            return Guide("오늘의 지구",
                         "대륙 사이로 넓은 대양이 펼쳐져요. 지도에서 남대서양을 중앙에 두고 판게아 시대로 돌아가 보세요. 이 바다가 어디로 사라질까요?",
                         "남대서양", Site(-25, -15))
        }
    }
}
