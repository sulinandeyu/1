# PT-PARAMETER-FREEDOM-001 进度与反向审计

日期：2026-12-01

## 当前状态

- 源码：`SOURCE_IMPLEMENTED / APPLE_CI_PENDING_RUNNER`
- Windows 四场景：`WINDOWS_CONTRACT_PROJECTION_COMPLETED`
- Apple Core Image：`PENDING`
- iPhone：`PENDING`
- 人工摄影审美：`AESTHETIC_OBJECTIVE_NOT_MET`

Windows 输出位于 `output/pt_parameter_freedom_001_20261201/`。它们是隔离投影，不是 Core Image 或真机证据。首轮完全放开暴露了颜色目标在 RGB 曲线和三段分级中重复执行的问题；当前源码将一个颜色目标响应预算分配给两个算子，同时保持完整参数数学域。第二轮仍显示颜色关系候选存在明显青蓝倾向，因此不得宣称自动审美选择已经完成。

## 已移除的生产限制

- 配方末端由产品审美范围改为渲染数学域：曝光、曲线、HSL、分级、局部曝光与局部颜色不再被微弱范围夹取。
- 区域参数不再按蒙版置信度二次缩小；置信度只决定能否执行并作为证据记录。
- `applyColorIntegrityGuards`、`applyContextStrategy`、`applyProblemSafetyLimits`、`applySceneStrategy` 已退出正式调用链并声明不可调用。
- 候选不因接近原图、肤色变化、中性色变化或像素差异大而加分/减分/回退。
- 正式 B 没有“全部失败后回退自然候选”；全部技术失败时明确失败。
- `photographicMasterV2` 是正常快门当前生产模式，不仅存在于诊断路径。

## 人物摄影边界

- 全局曝光、曲线、白平衡、八色域 HSL、三段分级、清晰度和纹理完整作用于人物/面部/皮肤像素。
- 渲染末端不再把皮肤像素混回原图；肤色、亮度、色温、饱和度变化只记录。
- 人物真实性只由“没有美颜、磨皮、祛痘、几何、修复、重建、生成式算子”保证。
- 人脸专属曝光与主体专属曝光保持为零，避免把人脸当成美颜局部算子；这不影响任何全局摄影参数。

## 仍保留的技术边界及依据

- 有限数与 Core Image 参数定义域：避免 NaN、无穷和滤镜非法输入。
- RGB 曲线单调锚点和 HSL/色彩立方体定义域：防止曲线反转及非法采样。
- 画布/文件错误、渲染回退、噪声放大、过硬细节、纯白溢出、绝对整图过饱和、蒙版边缘伪影：这些是输出像素故障，不是原图相似度保护。
- 语义蒙版不可用时跳过相应对象局部操作；全局摄影、亮度范围与颜色范围处理继续执行，不伪造对象识别。

## 四场景结论

- 影调结构与空间层次候选已明显不同于旧 B，室内不再只有约 0.55% 的近无变化。
- 颜色关系候选在秋季道路、室内和阴天树木中仍有偏青蓝问题；当前工程代理选择不具备人工偏好证据。
- 秋季道路所有 A-only 候选与 T 仍有明显影调/颜色差距；T 仅在渲染完成后用于后验比较。
- 因此当前摄影状态为 `AESTHETIC_OBJECTIVE_NOT_MET`，但参数自由、正式 B 接线和人物全局响应可以进入 Apple 编译/像素验证。

## 下一验证门槛

Apple CI #159 已真实启动并发现两个 Swift 编译错误；提交 `19e651ebaa8692e5d71e33ebe5efcf71b4477e84` 已修复孤立三元表达式和区域参数数学域裁剪方法。Apple CI #160 在 macOS runner 队列等待约 15 分钟后、尚未执行任何步骤即被外部调度取消；GitHub App 无 Actions 重跑权限。因此当前不能标记 Apple 验证通过，后续推送将重新触发同一完整工作流。

1. 完整 `swift test`。
2. macOS Core Image 像素测试。
3. iOS app-hosted 人物全局参数响应测试。
4. Simulator build。
5. 真实 iPhone A/B 与人工审美验证（本任务不上传 TestFlight）。
