import SwiftUI
import UIKit

struct PhotoPreviewView: View {
    let photo: CapturedPhoto
    let saveState: SaveState
    let onSave: () -> Void
    let onRetake: () -> Void

    @State private var selectedVersion: PhotoVersion = .edited
    @State private var selectedStageID: String?
    @State private var isPressingOriginal = false
    @State private var showsDebugSummary = false
    @State private var isExportingDiagnostics = false
    @State private var diagnosticArchive: DiagnosticArchiveShareItem?
    @State private var diagnosticExportError: String?
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    @State private var historical: ODDExport.HistoricalComparison?
    @State private var renderingHistory = false
    @State private var historyFailure: String?
#endif

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .ignoresSafeArea()
                    .overlay(alignment: .top) {
                        if isPressingOriginal {
                            versionBadge("原图")
                                .padding(.top, 86)
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                isPressingOriginal = true
                            }
                            .onEnded { _ in
                                isPressingOriginal = false
                            }
                    )
            } else {
                Text("无法预览照片")
                    .foregroundStyle(.white)
            }

            LinearGradient(
                colors: [.black.opacity(0.86), .clear, .clear, .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                ZStack {
                    VStack(spacing: 1) {
                        Text("小苏相机")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                        Text(currentDisplayTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: 150)
                    }

                    HStack(spacing: 10) {
                        Button(action: onRetake) {
                            Image(systemName: "xmark")
                                .font(.system(size: 17, weight: .bold))
                                .frame(width: 46, height: 46)
                                .background(.black.opacity(0.62), in: Circle())
                                .overlay {
                                    Circle().stroke(.white.opacity(0.16), lineWidth: 0.5)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("重拍")
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                        .disabled(renderingHistory || isExportingDiagnostics || saveState.isSaving)
#endif

                        Spacer()

                        Button {
                            showsDebugSummary.toggle()
                        } label: {
                            Image(systemName: showsDebugSummary ? "info.circle.fill" : "info.circle")
                                .font(.system(size: 19, weight: .semibold))
                                .frame(width: 46, height: 46)
                                .background(.black.opacity(0.62), in: Circle())
                                .overlay {
                                    Circle().stroke(.white.opacity(0.16), lineWidth: 0.5)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showsDebugSummary ? "隐藏成片信息" : "显示成片信息")

                        Button(action: onSave) {
                            ZStack {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 46, height: 46)

                                if saveState.isSaving {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(.black)
                                } else {
                                    Image(systemName: "square.and.arrow.down")
                                        .font(.system(size: 18, weight: .bold))
                                        .foregroundStyle(.black)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            photo.isDiagnosticImport
                                ? "保存 A/B 及可用的 C/D/E1/E2/M 诊断成片"
                                : (photo.hasCompletedProcessing
                                    ? "保存原图和 AI 成片"
                                    : "保存可恢复原图")
                        )
                        .disabled(saveState.isSaving || saveState.isCompleted || isExportingDiagnostics)
                    }
                }
                .foregroundStyle(.white)

                versionSelector
                    .padding(.top, 14)

                Text(compareHint)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.5), in: Capsule())
                    .padding(.top, 9)

                Spacer()

                saveStatusPill

                if showsDebugSummary {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                    if let evidence = photo.oddEvidence {
                        oddSummary(evidence)
                    } else {
                        debugSummary
                    }
#else
                    debugSummary
#endif
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .sheet(item: $diagnosticArchive) { item in
            DiagnosticShareSheet(activityItems: [item.url])
        }
        .alert("诊断导出失败", isPresented: Binding(
            get: { diagnosticExportError != nil },
            set: { if !$0 { diagnosticExportError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(diagnosticExportError ?? "未知错误")
        }
        .onAppear {
            if !photo.hasCompletedProcessing {
                selectedVersion = .original
            }
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
            if photo.hasCompletedProcessing, photo.oddEvidence != nil { selectedVersion = .odd }
#endif
        }
    }

    private var versionSelector: some View {
        HStack(spacing: 5) {
            ForEach(availableVersions) { version in
                Button {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
                    if version == .historical, historical == nil {
                        renderHistory()
                        return
                    }
                    historyFailure = nil
#endif
                    withAnimation(.easeOut(duration: 0.18)) {
                        selectedVersion = version
                        selectedStageID = nil
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: version.iconName)
                            .font(.system(size: 12, weight: .semibold))

                        Text(version.title(isDiagnosticImport: photo.isDiagnosticImport))
                            .font(.system(size: 13, weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selectedVersion == version && selectedStageID == nil ? .black : .white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(
                        selectedVersion == version && selectedStageID == nil
                            ? Color.white
                            : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看\(version.title(isDiagnosticImport: photo.isDiagnosticImport))")
                .accessibilityValue(
                    selectedVersion == version && selectedStageID == nil ? "已选择" : ""
                )
            }
        }
        .padding(5)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(.white.opacity(0.18), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("照片版本")
    }

    private var displayedImage: UIImage? {
        if isPressingOriginal {
            return photo.originalImage
        }

        if
            let selectedStageID,
            let preview = photo.processingStagePreviews.first(where: { $0.id == selectedStageID })
        {
            return UIImage(data: preview.imageData)
        }

        switch selectedVersion {
        case .original:
            return photo.originalImage
        case .edited:
            return photo.editedImage
        case .difference:
            return photo.differenceImage
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        case .odd:
            return photo.editedImage
        case .historical:
            return historical.flatMap { UIImage(data: $0.jpeg) }
#endif
        }
    }

    private var compareHint: String {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        if renderingHistory { return "正在从同一张原图生成历史 B…" }
        if let historyFailure { return "历史 B 对照失败，ODD 成片仍可保存。\(historyFailure)" }
#endif
        if let selectedStageID {
            return "正在查看：\(selectedStageID)；这不是顶部 B 正式成片，长按可查看 A 原图"
        }

        switch selectedVersion {
        case .edited:
            guard photo.hasCompletedProcessing else {
                return "本次没有通过质量检查的正式成片；当前仅保留原图"
            }
            return photo.isDiagnosticImport
                ? "当前为 B 正式算法成片；长按可临时查看 A 原图"
                : "长按照片可临时查看原图"
        case .original:
            return "已保留未经处理的原图"
        case .difference:
            return "A 原图与 B 正式成片的差异已放大 5 倍；不代表 D 或 M"
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        case .odd:
            return "长按查看原图，点历史 B 生成同图对照"
        case .historical:
            return "历史 B 仅供比较，右上角保存原图与 ODD 成片"
#endif
        }
    }

    private var availableVersions: [PhotoVersion] {
        guard photo.hasCompletedProcessing else { return [.original] }
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        if photo.oddEvidence != nil { return [.original, .odd, .historical] }
#endif
        return [.original, .edited, .difference]
    }

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    // The comparison is lazy and view-local. It cannot replace the edited
    // bytes held by CameraViewModel or create a second Photos transaction.
    private func renderHistory() {
        guard !renderingHistory, !isExportingDiagnostics, photo.oddEvidence != nil else { return }
        renderingHistory = true
        historyFailure = nil
        let input = CapturedPhoto(
            id: photo.id, originalImageData: photo.originalImageData,
            capturedAt: photo.capturedAt, skinMask: photo.skinMask
        )
        Task { @MainActor in
            defer { renderingHistory = false }
            do {
                historical = try await Task.detached(priority: .userInitiated) {
                    let history = try PhotoProcessingPipeline.processShutter(input, useODD: false)
                    return try ODDExport.HistoricalComparison(history)
                }.value
                selectedVersion = .historical
            } catch {
                historyFailure = error.localizedDescription
            }
        }
    }

    private func exportODD(includePhotos: Bool) {
        guard !renderingHistory, !isExportingDiagnostics, !saveState.isSaving else { return }
        isExportingDiagnostics = true
        diagnosticExportError = nil
        let capture = photo
        let status = saveState
        let comparison = historical
        Task { @MainActor in
            defer { isExportingDiagnostics = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try ODDExport.makeArchive(for: capture, saveState: status, includePhotos: includePhotos,
                                              historical: comparison)
                }.value
                diagnosticArchive = DiagnosticArchiveShareItem(url: url)
            } catch {
                diagnosticExportError = error.localizedDescription
            }
        }
    }

    private func oddSummary(_ evidence: CapturedPhoto.ODDEvidence) -> some View {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let commit = Bundle.main.object(forInfoDictionaryKey: "XGitCommitSHA") as? String ?? "unknown"
        let details = [
            photo.id.uuidString, "build \(build) · \(commit)",
            evidence.name, evidence.diagnostics, evidence.trace
        ].joined(separator: "\n")
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("ODD 实验 · \(evidence.name)").bold()
                Menu {
                    Button("仅导出数据") { exportODD(includePhotos: false) }
                    Button(evidence.rejection == nil ? "包含照片与蒙版" : "包含原图与失败记录") {
                        exportODD(includePhotos: true)
                    }
                } label: {
                    Label(isExportingDiagnostics ? "正在生成 ODD 诊断…" : "导出 ODD 诊断 ZIP",
                          systemImage: "archivebox")
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(.white, in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(isExportingDiagnostics || renderingHistory || saveState.isSaving)
                if evidence.rejection == nil {
                    Text(evidence.confirmedEditedSHA256 == nil
                        ? "FINAL 来自 ODD 预览，尚无相册保存确认。"
                        : "相册已确认保存，FINAL 与送存文件一致。")
                    Text("含照片时从原图重放 C/D/E。")
                    Text(historical == nil ? "需要对照可先点「历史 B」。" : "另含同图历史 B 对照，不参与 ODD。")
                }
                Text("仅在本机生成。原图可能含位置等信息，请自行选择分享目的地。")
                ShareLink("分享本次处理记录（不含照片）", item: details)
                Text(evidence.diagnostics)
                if let historyFailure { Text(historyFailure) }
                Text(evidence.trace).textSelection(.enabled)
            }
            .font(.caption)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .frame(maxHeight: 280)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 18))
    }
#endif

    private var currentDisplayTitle: String {
        if let selectedStageID {
            return selectedStageID
        }
        return selectedVersion.title(isDiagnosticImport: photo.isDiagnosticImport)
    }

    private func exportDiagnosticBundle() {
        guard !isExportingDiagnostics else { return }
        isExportingDiagnostics = true
        diagnosticExportError = nil
        let capturedPhoto = photo
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try DiagnosticBundleExporter().makeArchive(for: capturedPhoto) }
            DispatchQueue.main.async {
                isExportingDiagnostics = false
                switch result {
                case let .success(url):
                    diagnosticArchive = DiagnosticArchiveShareItem(url: url)
                case let .failure(error):
                    diagnosticExportError = error.localizedDescription
                }
            }
        }
    }

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
    private func exportProductionCaptureEvidence() {
        guard !isExportingDiagnostics else { return }
        isExportingDiagnostics = true
        diagnosticExportError = nil
        let capturedPhoto = photo
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try DiagnosticBundleExporter().makeProductionCaptureArchive(for: capturedPhoto)
            }
            DispatchQueue.main.async {
                isExportingDiagnostics = false
                switch result {
                case let .success(url):
                    diagnosticArchive = DiagnosticArchiveShareItem(url: url)
                case let .failure(error):
                    diagnosticExportError = error.localizedDescription
                }
            }
        }
    }

    private func exportRejectedProductionCaptureEvidence() {
        guard !isExportingDiagnostics else { return }
        isExportingDiagnostics = true
        diagnosticExportError = nil
        let capturedPhoto = photo
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try DiagnosticBundleExporter().makeRejectedProductionCaptureArchive(for: capturedPhoto)
            }
            DispatchQueue.main.async {
                isExportingDiagnostics = false
                switch result {
                case let .success(url): diagnosticArchive = DiagnosticArchiveShareItem(url: url)
                case let .failure(error): diagnosticExportError = error.localizedDescription
                }
            }
        }
    }
#endif

    @ViewBuilder
    private var saveStatusPill: some View {
        if let message = saveState.message {
            Text(message)
                .font(.callout)
                .foregroundStyle(saveState.textColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.black.opacity(0.7), in: Capsule())
                .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private var debugSummary: some View {
        let diagnostics = PhotoDiagnostics(photo: photo)

        if diagnostics.isEmpty {
            VStack(spacing: 10) {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
                if !photo.isDiagnosticImport, photo.rejectedFormalBEvidence != nil {
                    Button(action: exportRejectedProductionCaptureEvidence) {
                        Label(
                            isExportingDiagnostics ? "正在生成 rejected 证据…" : "导出 rejected B 故障证据 ZIP",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(.orange, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(isExportingDiagnostics)
                }
#endif
                debugPill("暂无可接受成片诊断信息")
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
                    if !photo.isDiagnosticImport, photo.hasCompletedProcessing {
                        Button(action: exportProductionCaptureEvidence) {
                            HStack(spacing: 8) {
                                if isExportingDiagnostics {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(.black)
                                } else {
                                    Image(systemName: "archivebox")
                                }
                                Text(isExportingDiagnostics
                                    ? "正在生成正式 B 取证 ZIP…"
                                    : "导出本次正常拍照 A/B 取证 ZIP")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(isExportingDiagnostics)
                        .accessibilityLabel("导出本次正常拍照原图与正式 B 证据 ZIP")
                    }
#endif

                    if photo.isDiagnosticImport {
                        Button(action: exportDiagnosticBundle) {
                            HStack(spacing: 8) {
                                if isExportingDiagnostics {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                        .tint(.black)
                                } else {
                                    Image(systemName: "archivebox")
                                }
                                Text(isExportingDiagnostics ? "正在生成诊断 ZIP…" : "导出相册导入诊断 ZIP（不含 ODD）")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(isExportingDiagnostics)
                        .accessibilityLabel("导出相册导入诊断 ZIP，不含 ODD 快门成片")
                    }

                    if !photo.processingStagePreviews.isEmpty {
                        stagePreviewStrip
                    }

                    ForEach(diagnostics.sections) { section in
                        diagnosticSection(section)
                    }
                }
                .padding(14)
            }
            .frame(maxHeight: 280)
            .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(.white.opacity(0.14), lineWidth: 0.5)
            }
        }
    }

    private var stagePreviewStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("逐阶段像素预览")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(photo.processingStagePreviews) { preview in
                        Button {
                            selectedVersion = .edited
                            selectedStageID = selectedStageID == preview.id ? nil : preview.id
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                if let image = UIImage(data: preview.imageData) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 82, height: 62)
                                        .clipped()
                                }

                                Text(preview.name)
                                    .font(.system(size: 9, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(
                                selectedStageID == preview.id
                                    ? Color.blue.opacity(0.7)
                                    : Color.white.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 7)
                            )
                        }
                    }
                }
            }
        }
    }

    private func debugPill(
        _ text: String,
        color: Color = .white.opacity(0.86),
        lineLimit: Int = 1
    ) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(lineLimit)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func diagnosticSection(_ section: PhotoDiagnosticSection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(section.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(section.items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Text(item.label)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.58))
                            .frame(width: 62, alignment: .leading)

                        Text(item.value)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func versionBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.black.opacity(0.58), in: Capsule())
    }
}

private extension SaveState {
    var textColor: Color {
        switch self {
        case .idle,
             .saving,
             .savingOriginalOnly,
             .saved,
             .savedOriginalOnly,
             .savedOriginalMemoryRescue,
             .savedDiagnosticBundle,
             .processingFailedOriginalAvailable:
            return .white
        case .originalRetentionFailed, .needsReconciliation, .failed:
            return .red
        }
    }
}

private enum PhotoVersion: String, Identifiable {
    case original
    case edited
    case difference
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
    case odd
    case historical
#endif

    var id: String {
        rawValue
    }

    func title(isDiagnosticImport: Bool) -> String {
        switch self {
        case .original:
            return isDiagnosticImport ? "A 原图" : "原图"
        case .edited:
            return isDiagnosticImport ? "B 正式成片" : "AI 成片"
        case .difference:
            return isDiagnosticImport ? "A↔B 差异" : "差异"
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        case .odd:
            return "ODD 成片"
        case .historical:
            return "历史 B"
#endif
        }
    }

    var iconName: String {
        switch self {
        case .original:
            return "photo"
        case .edited:
            return "wand.and.stars"
        case .difference:
            return "circle.lefthalf.filled"
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
        case .odd:
            return "camera.filters"
        case .historical:
            return "clock.arrow.circlepath"
#endif
        }
    }
}

private struct DiagnosticArchiveShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct DiagnosticShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

