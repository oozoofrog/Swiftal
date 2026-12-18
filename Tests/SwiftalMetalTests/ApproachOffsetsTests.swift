import SwiftalCore
import Testing

struct ApproachOffsetsTests {
    private let zero = ApproachOffsets(primary: .zero)
    private let a = ApproachOffsets(primary: [1, 2, 3])
    private let b = ApproachOffsets(primary: [-1, 0, 1], secondary: [4, 5, 6])

    private func triangle(_ offsets: [ApproachOffsets] = []) -> Mesh3D {
        let points: [SIMD3<Float>] = [[0, 0, 0], [1, 0, 0], [0, 1, 0]]
        let vertices = points.map { Vertex3D(position: $0, normal: [0, 0, 1], color: .white) }
        var mesh = Mesh3D(vertices: vertices, indices: [0, 1, 2])
        mesh.approachOffsets = offsets
        return mesh
    }

    @Test func gpuLayoutAndIndependentDisplacements() {
        #expect(MemoryLayout<ApproachOffsets>.stride == 32)
        #expect(MemoryLayout<ApproachOffsets>.offset(of: \.primary) == 0)
        #expect(MemoryLayout<ApproachOffsets>.offset(of: \.secondary) == 16)
        #expect(a.secondary == .zero)
        var changed = a
        changed.secondary = b.secondary
        #expect(changed != a)
        #expect(changed.primary == a.primary)
        changed.primary = b.primary
        #expect(changed == b)
    }

    @Test func transitionOptionsAreIndependentAndOptIn() {
        let original = ParticleAttraction.PrismTransition(extent: 80, contacts: .zero)
        #expect(original.approachWindow == nil)
        #expect(!original.contactWake)
        var transition = original
        let window = SIMD4<Float>(0, 0.6, 0.4, 1)
        transition.approachWindow = window
        #expect(transition != original)
        #expect(!transition.contactWake)
        transition.contactWake = true
        #expect(transition.approachWindow == window)
        transition.approachWindow = nil
        #expect(transition != original)
        transition.contactWake = false
        #expect(transition == original)
    }

    @Test func appendPadsOnlyBetweenPrefixes() {
        var mesh = triangle([a])
        mesh.append(triangle())
        #expect(mesh.approachOffsets == [a])
        mesh.append(triangle([b, a]))
        #expect(mesh.approachOffsets == [a, zero, zero, zero, zero, zero, b, a])
        #expect(mesh.indices == [0, 1, 2, 3, 4, 5, 6, 7, 8])
        #expect(mesh.vertices == triangle().vertices + triangle().vertices + triangle().vertices)
        #expect((triangle() + triangle()).approachOffsets.isEmpty)
    }

    @Test func excessEntriesCannotAttachToLaterVertices() {
        let left = triangle([a, a, a, b])
        let right = triangle([b, b, b, a])
        #expect((left + right).approachOffsets == [a, a, a, b, b, b])
        #expect((left + triangle()).approachOffsets == [a, a, a])
        #expect(left.approachOffsets.count == 4)
    }

    @Test func combineCountsVerticesOnly() {
        let endpoint = Line3DVertex(position: .zero, color: .white, width: 1)
        var lines = Mesh3D(lines: [endpoint, endpoint])
        lines.approachOffsets = [b]
        let mesh = Mesh3D.combine([triangle(), lines, .empty, triangle([a])])
        #expect(mesh.approachOffsets == [zero, zero, zero, a])
        #expect(mesh.segmentCount == 1)
        #expect(mesh.triangleCount == 2)
    }
}
