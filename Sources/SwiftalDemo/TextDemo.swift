import Swiftal

/// Run with swift run SwiftalDemo --text
struct TextDemo: SwiftalView {
    private let title = Signal("한글 👩🏽‍💻  ·  東京  ·  مرحبا")
    private let source = Signal("""
    # 여행 노트 🌏

    **서울**에서 *Tokyo*까지  ·  café  ·  नमस्ते
    - 한글과 이모지 👨‍👩‍👧‍👦
    - Inline code: `Text(markdown: source)`
    """)

    var body: some SwiftalView {
        VStack(alignment: .leading, spacing: 12) {
            Text("다국어 입력").font(FontSpec(size: 20, weight: .bold))
            TextField(id: "title", text: title.value, placeholder: "제목", font: FontSpec(size: 17),
                      onChange: { title.value = $0 })
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Markdown 원문").foregroundColor(.cyan)
                    TextArea(id: "source", text: source.value, placeholder: "내용을 입력하세요",
                             font: FontSpec(size: 16), onChange: { source.value = $0 })
                }.frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 10) {
                    Text("미리보기").foregroundColor(.cyan)
                    Text(title.value, lineLimit: 1).font(FontSpec(size: 17, weight: .semibold))
                    Text(markdown: source.value, lineLimit: 14).font(FontSpec(size: 16, lineSpacing: 5))
                    Spacer()
                }.frame(maxWidth: .infinity)
            }
        }.padding(24)
    }
}
