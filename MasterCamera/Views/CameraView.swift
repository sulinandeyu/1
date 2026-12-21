import PhotosUI
import SwiftUI

struct CameraView: View {
    @StateObject private var viewModel = CameraViewModel()
    @State private var selectedSample: PhotosPickerItem?
    @State private var selectedBatchSamples: [PhotosPickerItem] = []
    @State private var selectedTask2AValidationPair: [PhotosPickerItem] = []
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
    @State private var selectedPTLearnOraclePair: [PhotosPickerItem] = []
#endif

    var body: some View {
        GeometryReader { geometry in
            let isCompact = geometry.size.height < 720

            ZStack {
                Color(red: 0.025, green: 0.027, blue: 0.032)
                    .ignoresSafeArea()

                VStack(spacing: isCompact ? 8 : 12) {
                    topBar
                        .padding(.horizontal, 18)

                    viewfinder
                        .frame(maxWidth: 620, maxHeight: .infinity)
                        .layoutPriority(1)
                        .padding(.horizontal, isCompact ? 10 : 14)

                    controlDeck(isCompact: isCompact)
                        .padding(.horizontal, 14)
                }
                .padding(.top, isCompact ? 4 : 8)
                .padding(.bottom, isCompact ? 6 : 10)

                if let message = viewModel.state.message ?? viewModel.errorMessage {
                    messageOverlay(message)
                }

                if viewModel.processingState.isProcessing {
                    processingOverlay(
                        viewModel.processingState,
                        batchProgress: viewModel.diagnosticBatchProgress
                    )
                }
            }
        }
        .onAppear(perform: viewModel.onAppear)
        .onDisappear(perform: viewModel.onDisappear)
        .fullScreenCover(item: $viewModel.capturedPhoto) { photo in
            PhotoPreviewView(
                photo: viewModel.capturedPhoto?.id == photo.id ? (viewModel.capturedPhoto ?? photo) : photo,
                saveState: viewModel.saveState,
                onSave: viewModel.saveCapturedPhoto,
                onRetake: viewModel.dismissPreview
            )
        }
        .sheet(item: $viewModel.diagnosticBatchArchive) { archive in
            DiagnosticShareSheet(activityItems: [archive.url])
        }
        .onChange(of: selectedSample) { _, newValue in
            guard let newValue else { return }
            Task {
                defer { selectedSample = nil }
                do {
                    guard let data = try await newValue.loadTransferable(type: Data.self) else {
                        viewModel.reportImportFailure("无法读取所选样片。")
                        return
                    }
                    viewModel.processImportedPhotoData(data)
                } catch {
                    viewModel.reportImportFailure("导入样片失败：\(error.localizedDescription)")
                }
            }
        }
        .onChange(of: selectedBatchSamples) { _, newValue in
            guard !newValue.isEmpty else { return }
            viewModel.processImportedPhotoBatch(newValue)
            selectedBatchSamples = []
        }
        .onChange(of: selectedTask2AValidationPair) { _, newValue in
            guard newValue.count == 2 else { return }
            let pair = newValue
            selectedTask2AValidationPair = []
            Task {
                do {
                    guard let source = try await pair[0].loadTransferable(type: Data.self),
                          let target = try await pair[1].loadTransferable(type: Data.self),
                          !source.isEmpty, !target.isEmpty
                    else {
                        viewModel.reportImportFailure("Task 2-A 需要依次选择原图 A 与独立参考 T。")
                        return
                    }
                    viewModel.processTask2AValidation(sourceData: source, targetData: target)
                } catch {
                    viewModel.reportImportFailure("Task 2-A A/T 读取失败：\(error.localizedDescription)")
                }
            }
        }
#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
        .onChange(of: selectedPTLearnOraclePair) { _, newValue in
            guard newValue.count == 2 else { return }
            let pair = newValue
            selectedPTLearnOraclePair = []
            Task {
                do {
                    guard let source = try await pair[0].loadTransferable(type: Data.self),
                          let target = try await pair[1].loadTransferable(type: Data.self),
                          !source.isEmpty, !target.isEmpty
                    else {
                        viewModel.reportImportFailure("PT-LEARN ORACLE 需要依次选择原图 A 与独立参考 T。")
                        return
                    }
                    viewModel.processPTLearnOracleValidation(
                        sourceData: source,
                        targetData: target
                    )
                } catch {
                    viewModel.reportImportFailure("PT-LEARN ORACLE A/T 读取失败：\(error.localizedDescription)")
                }
            }
        }
#endif
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("小苏相机")
                    .font(.system(size: 20, weight: .bold, design: .rounded))

                HStack(spacing: 6) {
                    Circle()
                        .fill(cameraStatusColor)
                        .frame(width: 6, height: 6)

                    Text(cameraStatusText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.58))
                }
            }
            .foregroundStyle(.white)

            Spacer()

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE || DEBUG
            Menu {
                Picker("快门处理引擎", selection: $viewModel.useODD) {
                    Text("ODD 实验").tag(true)
                    Text("历史 B").tag(false)
                }
            } label: {
                Label(viewModel.useODD ? "ODD 实验" : "历史 B", systemImage: "chevron.down")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 34)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }
            .disabled(viewModel.state == .capturing || viewModel.processingState.isProcessing)
#else
            Label("AI 自动", systemImage: "sparkles")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(Color.white.opacity(0.08), in: Capsule())
                .overlay {
                    Capsule().stroke(Color.white.opacity(0.1), lineWidth: 0.5)
                }
#endif

            Button(action: viewModel.switchCamera) {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.1), in: Circle())
                    .overlay {
                        Circle()
                            .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                    }
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换摄像头")
            .disabled(viewModel.state == .capturing || viewModel.processingState.isProcessing)
        }
        .frame(height: 52)
    }

    private var viewfinder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.black)

            CameraPreview(
                session: viewModel.cameraManager.session,
                onTapToFocus: viewModel.focusAndExpose
            )

            LinearGradient(
                colors: [Color.black.opacity(0.26), .clear, Color.black.opacity(0.18)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            ViewfinderGrid()
                .stroke(Color.white.opacity(0.19), lineWidth: 0.5)
                .allowsHitTesting(false)

            VStack {
                HStack {
                    Label("智能取景", systemImage: "viewfinder")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(.black.opacity(0.42), in: Capsule())

                    Spacer()
                }

                Spacer()

                Text("轻触画面进行对焦与测光")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.66))
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background(.black.opacity(0.38), in: Capsule())
            }
            .padding(13)
            .allowsHitTesting(false)
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("相机取景画面")
    }

    private func controlDeck(isCompact: Bool) -> some View {
        VStack(spacing: isCompact ? 8 : 12) {
            zoomControl

            if viewModel.recoverableOriginalCount > 0 {
                Button(action: viewModel.restoreLatestPendingOriginal) {
                    Label(
                        "恢复待保存原图（\(viewModel.recoverableOriginalCount)）",
                        systemImage: "arrow.clockwise.icloud"
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Color.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.processingState.isProcessing)
                .accessibilityLabel("恢复尚未确认保存的原图")
            }

            HStack(alignment: .center) {
                PhotosPicker(selection: $selectedSample, matching: .images) {
                    controlButton(icon: "photo.on.rectangle.angled", title: "相册")
                }
                .disabled(viewModel.processingState.isProcessing)
                .accessibilityLabel("从相册导入照片")

                Spacer()

                Button(action: viewModel.capturePhoto) {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.26), lineWidth: 2)
                            .frame(width: isCompact ? 72 : 78, height: isCompact ? 72 : 78)

                        Circle()
                            .fill(Color.white)
                            .frame(width: isCompact ? 60 : 66, height: isCompact ? 60 : 66)

                        Circle()
                            .stroke(Color.black.opacity(0.12), lineWidth: 1)
                            .frame(width: isCompact ? 58 : 64, height: isCompact ? 58 : 64)
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("拍照")
                .disabled(viewModel.state != .ready || viewModel.processingState.isProcessing)

                Spacer()

                PhotosPicker(
                    selection: $selectedBatchSamples,
                    maxSelectionCount: 7,
                    selectionBehavior: .ordered,
                    matching: .images
                ) {
                    controlButton(icon: "square.stack.3d.up", title: "批量取证")
                        .foregroundStyle(Color(red: 0.76, green: 0.88, blue: 1))
                }
                .disabled(viewModel.processingState.isProcessing)
                .accessibilityLabel("批量选择最多七张原图并生成诊断证据")
            }

            PhotosPicker(
                selection: $selectedTask2AValidationPair,
                maxSelectionCount: 2,
                selectionBehavior: .ordered,
                matching: .images
            ) {
                Label("Task 2-A：依次选择 A、T 并生成本机 R-I", systemImage: "slider.horizontal.3")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(red: 0.78, green: 0.88, blue: 1))
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(Color.white.opacity(0.07), in: Capsule())
            }
            .disabled(viewModel.processingState.isProcessing)
            .accessibilityLabel("依次选择原图 A 和研究参考 T，在本机生成 Task 2-A 渲染证据")

#if XIAOSU_INTERNAL_CAPTURE_EVIDENCE
            PhotosPicker(
                selection: $selectedPTLearnOraclePair,
                maxSelectionCount: 2,
                selectionBehavior: .ordered,
                matching: .images
            ) {
                Label("PT-LEARN ORACLE：依次选择 A、T", systemImage: "function")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(red: 0.94, green: 0.79, blue: 0.45))
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(Color.white.opacity(0.07), in: Capsule())
            }
            .disabled(viewModel.processingState.isProcessing)
            .accessibilityLabel("依次选择原图 A 和研究参考 T，在本机使用固定 ORACLE 参数合同生成 Apple 成片")
#endif
        }
        .padding(.horizontal, 16)
        .padding(.top, isCompact ? 10 : 13)
        .padding(.bottom, isCompact ? 10 : 14)
        .background(
            Color(red: 0.055, green: 0.06, blue: 0.07),
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.white.opacity(0.1), lineWidth: 0.6)
        }
    }

    private func controlButton(icon: String, title: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .frame(height: 22)

            Text(title)
                .font(.system(size: 10, weight: .semibold))
        }
        .frame(width: 58, height: 50)
        .foregroundStyle(.white.opacity(0.88))
        .contentShape(Rectangle())
    }

    private var zoomControl: some View {
        HStack(spacing: 12) {
            Image(systemName: "minus")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.38))

            if viewModel.maximumZoomFactor > 1.0 {
                Slider(
                    value: Binding(
                        get: { Double(viewModel.zoomFactor) },
                        set: { viewModel.setZoomFactor(CGFloat($0)) }
                    ),
                    in: 1.0...Double(viewModel.maximumZoomFactor),
                    step: 0.1
                )
                .tint(Color.white.opacity(0.76))
                .disabled(viewModel.state != .ready)
                .accessibilityLabel("相机倍率")
                .accessibilityValue(String(format: "%.1f 倍", viewModel.zoomFactor))
            } else {
                Capsule()
                    .fill(Color.white.opacity(0.16))
                    .frame(height: 3)
                    .accessibilityHidden(true)
            }

            Text(String(format: "%.1f×", viewModel.zoomFactor))
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(width: 40)

            Image(systemName: "plus")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.38))
        }
        .frame(height: 28)
    }

    private var cameraStatusText: String {
        switch viewModel.state {
        case .idle:
            return "正在准备"
        case .checkingPermission:
            return "检查相机权限"
        case .permissionDenied:
            return "需要相机权限"
        case .configuring:
            return "正在启动镜头"
        case .ready:
            return "摄影智能已就绪"
        case .capturing:
            return "正在拍摄"
        case .failed:
            return "相机暂不可用"
        }
    }

    private var cameraStatusColor: Color {
        switch viewModel.state {
        case .ready:
            return Color(red: 0.35, green: 0.86, blue: 0.58)
        case .permissionDenied, .failed:
            return Color(red: 1, green: 0.42, blue: 0.4)
        default:
            return Color(red: 1, green: 0.76, blue: 0.32)
        }
    }

    private func processingOverlay(
        _ state: ProcessingState,
        batchProgress: DiagnosticBatchProgress?
    ) -> some View {
        VStack(spacing: 16) {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.large)
                .tint(.white)

            VStack(spacing: 6) {
                Text(batchProgress?.title ?? state.title)
                    .font(.headline)

                Text(batchProgress?.subtitle ?? state.subtitle)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: 310)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.6)
        }
        .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
        .padding()
    }

    private func messageOverlay(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 30, weight: .medium))

            Text(message)
                .font(.body)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(22)
        .frame(maxWidth: 310)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.6)
        }
        .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
        .padding()
    }
}

private struct ViewfinderGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction in [1.0 / 3.0, 2.0 / 3.0] {
            let x = rect.minX + rect.width * fraction
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))

            let y = rect.minY + rect.height * fraction
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

#Preview {
    CameraView()
}

