// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct AvatarCropScreen: View {
    let image: CGImage
    let chooseAgain: () -> Void
    let cancel: () -> Void
    let save: (AvatarCrop) async throws -> Void

    @State private var crop: AvatarCrop
    @State private var previousDrag = CGSize.zero
    @State private var initialZoom: CGFloat?
    @GestureState private var dragging = false
    @GestureState private var magnifying = false
    @State private var saving = false
    @State private var issue: String?

    init(image: CGImage, chooseAgain: @escaping () -> Void, cancel: @escaping () -> Void, save: @escaping (AvatarCrop) async throws -> Void) {
        self.image = image
        self.chooseAgain = chooseAgain
        self.cancel = cancel
        self.save = save
        _crop = State(initialValue: AvatarCrop(width: image.width, height: image.height))
    }

    var body: some View {
        VStack(spacing: 16) {
            GeometryReader { geometry in
                let side = min(geometry.size.width, geometry.size.height)
                preview(side: side)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("拖动照片调整位置，双指缩放。").font(.subheadline).foregroundStyle(.secondary)
            Slider(value: Binding(get: { crop.zoom }, set: { crop.setZoom($0) }), in: AvatarCrop.zoomRange) {
                Text("照片缩放")
            } minimumValueLabel: { Image(systemName: "minus.magnifyingglass") }
              maximumValueLabel: { Image(systemName: "plus.magnifyingglass") }
            Button("重新选择照片", action: chooseAgain)
            if let issue { Text(issue).font(.footnote).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding()
        .disabled(saving)
        .interactiveDismissDisabled()
        .navigationTitle("裁剪头像")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancel).disabled(saving) }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView("正在保存") }
                else { Button(issue == nil ? "确认" : "重试保存") { Task { await confirm() } } }
            }
        }
    }

    private func preview(side: CGFloat) -> some View {
        ZStack {
            Color.white
            if let pixels = image.cropping(to: crop.rect) {
                Image(decorative: pixels, scale: 1).resizable().interpolation(.high)
            }
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(.secondary.opacity(0.4), lineWidth: 1) }
        .contentShape(Circle())
        .gesture(DragGesture().updating($dragging) { _, active, _ in active = true }.onChanged { value in
            let delta = CGSize(width: value.translation.width - previousDrag.width,
                               height: value.translation.height - previousDrag.height)
            crop.move(by: delta, in: side)
            previousDrag = value.translation
        })
        .onChange(of: dragging) { if !dragging { previousDrag = .zero } }
        .simultaneousGesture(MagnifyGesture().updating($magnifying) { _, active, _ in active = true }.onChanged { value in
            let start = initialZoom ?? crop.zoom
            initialZoom = start
            crop.setZoom(start * value.magnification)
        })
        .onChange(of: magnifying) { if !magnifying { initialZoom = nil } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("圆形头像预览")
        .accessibilityAction(named: "向左移动照片") { crop.move(by: CGSize(width: -side / 10, height: 0), in: side) }
        .accessibilityAction(named: "向右移动照片") { crop.move(by: CGSize(width: side / 10, height: 0), in: side) }
        .accessibilityAction(named: "向上移动照片") { crop.move(by: CGSize(width: 0, height: -side / 10), in: side) }
        .accessibilityAction(named: "向下移动照片") { crop.move(by: CGSize(width: 0, height: side / 10), in: side) }
    }

    @MainActor
    private func confirm() async {
        guard !saving else { return }
        saving = true
        issue = nil
        defer { saving = false }
        do {
            try await save(crop)
        } catch is CancellationError {
            cancel()
        } catch { issue = error.localizedDescription }
    }
}
