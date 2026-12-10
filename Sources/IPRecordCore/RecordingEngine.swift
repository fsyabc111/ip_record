import Foundation

public struct EngineState: Sendable {
  public var revision: UInt64 = 0
  public var paused = false
  public var sleeping = false
  public var stopping = false
  public var storageError: String?
  public var checking = false
  public var qualityChecking = false
  public var currentConfirmed = false
  public var saved: SavedState?
  public var pendingNetwork: NetworkSnapshot?
  public var unsaved: Observation?
  public var message: String?
  public var rounds = 0
  public var requests = 0
  public init() {}
  public var title: String {
    if stopping { return "停止中" }
    if storageError != nil { return "无法保存记录" }
    if paused { return "已暂停" }
    if sleeping { return "睡眠中" }
    return "记录中"
  }
  public var activeQuality: IPQualityResult? {
    guard storageError == nil, !paused, !sleeping, !stopping, currentConfirmed,
      let obs = saved?.observation
    else { return nil }
    if obs.v4.status == "confirmed", let q = obs.v4.quality, q.status == "confirmed" {
      return q
    }
    if obs.v6.status == "confirmed", let q = obs.v6.quality, q.status == "confirmed" {
      return q
    }
    return nil
  }
  public var purityTier: PurityColorTier? {
    activeQuality?.purityScore.flatMap(PurityColorTier.init(score:))
  }
}
public actor RecordingEngine {
  private let store: HistoryStore
  private let geo: GeoResolver
  private let probe: any IPProbing
  private let qualityProbe: (any IPQualityProbing)?
  public nonisolated let epoch: EventEpoch
  private let snapshot: @Sendable (String) -> NetworkSnapshot
  private let update: @Sendable (EngineState) -> Void
  private let systemEvents: Bool
  private let clock: @Sendable () -> TimeInterval
  private var events: NetworkEvents?
  private var state = EngineState()
  private var qualityConfig: QualityConfig
  private var qualityCache: [String: (result: IPQualityResult, checkedAt: TimeInterval)] = [:]
  private var contextID = UUID().uuidString
  private var contextFingerprint: String?
  private var interval: TimeInterval
  private var timer: Task<Void, Never>?
  private var debounce: Task<Void, Never>?
  private var round: Task<Void, Never>?
  private var pending = Set<String>()
  private var firstEvent: TimeInterval?
  private var lastEvent: TimeInterval = 0
  private var lastProbe: TimeInterval = -.infinity
  private var lastFinished: TimeInterval = -.infinity
  private var initialized = false
  public init(
    store: HistoryStore, geo: GeoResolver, probe: any IPProbing = PublicIPProbe(),
    qualityProbe: (any IPQualityProbing)? = nil, qualityConfig: QualityConfig = QualityConfig(),
    epoch: EventEpoch = EventEpoch(), interval: TimeInterval = 300, systemEvents: Bool = true,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    snapshot: @escaping @Sendable (String) -> NetworkSnapshot = {
      NetworkSnapshotter().readSnapshot(path: $0)
    }, update: @escaping @Sendable (EngineState) -> Void = { _ in }
  ) {
    self.store = store
    self.geo = geo
    self.probe = probe
    self.qualityProbe = qualityProbe
    self.qualityConfig = qualityConfig
    self.epoch = epoch
    self.interval = interval
    self.systemEvents = systemEvents
    self.clock = clock
    self.snapshot = snapshot
    self.update = update
  }
  private var now: TimeInterval { clock() }
  private var canCheck: Bool {
    initialized && !state.paused && !state.sleeping && !state.stopping && state.storageError == nil
  }
  private func publish() {
    state.revision &+= 1
    update(state)
  }
  public func status() -> EngineState { state }
  public func start(paused: Bool) async {
    guard !initialized else { return }
    initialized = true
    state.paused = paused
    do { state.saved = try await store.beginSession() } catch {
      blockStorage(error)
      return
    }
    await geo.prepare()
    if !paused {
      subscribe()
      trigger("start")
    }
    publish()
  }
  private func subscribe() {
    guard systemEvents, events == nil else { return }
    let events = NetworkEvents(epoch: epoch) { [weak self] reason in
      Task { await self?.networkEvent(reason) }
    }
    self.events = events
    events.start()
  }
  private func unsubscribe() {
    events?.stop()
    events = nil
  }
  private func blockStorage(_ error: any Error) {
    state.storageError = error.localizedDescription
    state.checking = false
    state.currentConfirmed = false
    epoch.bump()
    round?.cancel()
    timer?.cancel()
    debounce?.cancel()
    unsubscribe()
    publish()
    schedule(after: 300, reason: "storageRetry")
  }
  public func networkEvent(_ reason: String) {
    guard canCheck else { return }
    state.currentConfirmed = false
    round?.cancel()
    pending.insert(reason)
    if firstEvent == nil { firstEvent = now }
    lastEvent = now
    let delay = min(2, max(0, 10 - (now - (firstEvent ?? now))))
    debounce?.cancel()
    debounce = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(100))
        await self?.flushEvents()
      } catch {}
    }
    publish()
  }
  func flushEvents() {
    guard canCheck else { return }
    let unstable = now - lastEvent < 1.9
    firstEvent = nil
    let reasons = pending
    pending.removeAll()
    launch(reasons.isEmpty ? ["network"] : reasons, unstable: unstable)
  }
  public func checkNow() {
    guard canCheck else { return }
    if round != nil {
      state.message = "正在检查，已合并本次操作"
      publish()
      return
    }
    if now - lastFinished < 10 {
      state.message = "已显示刚完成的检查结果"
      publish()
      return
    }
    trigger("manual")
  }
  public func setInterval(_ seconds: TimeInterval) {
    interval = [300.0, 900.0, 1800.0].contains(seconds) ? seconds : 300
    if canCheck && round == nil { schedule(after: interval, reason: "timer") }
  }
  public func setQualityConfig(_ config: QualityConfig) {
    if config.mode != qualityConfig.mode || config.ipapiKey != qualityConfig.ipapiKey {
      qualityCache.removeAll()
    }
    qualityConfig = config
  }
  private func reusableQuality(for address: IPAddress, previous: ProbeResult?) -> IPQualityResult? {
    if let cached = qualityCache[address.text] {
      if cached.result.status == "confirmed" { return cached.result }
      if now - cached.checkedAt < 900 { return cached.result }
    }
    if let prev = previous, prev.address == address, let quality = prev.quality,
      quality.status == "confirmed"
    {
      qualityCache[address.text] = (quality, now)
      return quality
    }
    return nil
  }
  public func recheckQuality() async {
    guard canCheck, let qualityProbe else { return }
    if round != nil {
      state.message = "正在检查网络出口，请稍候"
      publish()
      return
    }
    if state.qualityChecking { return }
    guard let saved = state.saved else {
      state.message = "当前暂无已确认的公网地址"
      publish()
      return
    }
    let v4Address = saved.observation.v4.status == "confirmed" ? saved.observation.v4.address : nil
    let v6Address = saved.observation.v6.status == "confirmed" ? saved.observation.v6.address : nil
    guard v4Address != nil || v6Address != nil else {
      state.message = "当前暂无已确认的公网地址"
      publish()
      return
    }
    let stamp = epoch.value
    let config = qualityConfig
    state.qualityChecking = true
    state.message = nil
    publish()
    async let q4Task: IPQualityResult? =
      v4Address != nil ? await qualityProbe.probe(v4Address!, config: config) : nil
    async let q6Task: IPQualityResult? =
      v6Address != nil ? await qualityProbe.probe(v6Address!, config: config) : nil
    let (q4, q6) = await (q4Task, q6Task)
    guard canCheck, stamp == epoch.value, !Task.isCancelled else {
      state.qualityChecking = false
      publish()
      return
    }
    if let v4Address, let q4, q4.status != "cancelled" {
      qualityCache[v4Address.text] = (q4, now)
    }
    if let v6Address, let q6, q6.status != "cancelled" {
      qualityCache[v6Address.text] = (q6, now)
    }
    do {
      let counter = epoch
      if let updated = try await store.updateQuality(
        v4: q4?.status == "cancelled" ? nil : q4,
        v6: q6?.status == "cancelled" ? nil : q6,
        isValid: { counter.value == stamp })
      {
        state.saved = updated
      }
      state.qualityChecking = false
      publish()
    } catch is CancellationError {
      state.qualityChecking = false
      publish()
    } catch {
      state.qualityChecking = false
      blockStorage(error)
    }
  }
  private func trigger(_ reason: String) { launch([reason]) }
  private func launch(_ reasons: Set<String>, unstable: Bool = false) {
    guard canCheck else { return }
    guard round == nil else {
      pending.formUnion(reasons)
      return
    }
    timer?.cancel()
    debounce?.cancel()
    round = Task { [weak self] in await self?.performRound(reasons, unstable: unstable) }
  }
  private func performRound(_ reasons: Set<String>, unstable: Bool) async {
    let stamp = epoch.value
    let started = Date()
    guard canCheck, !Task.isCancelled else {
      finishRound(stale: true)
      return
    }
    let network = snapshot(events?.pathStatus ?? "satisfied")
    guard stamp == epoch.value, !Task.isCancelled else {
      finishRound(stale: true)
      return
    }
    let changed = contextFingerprint != network.fingerprint
    if changed {
      contextID = UUID().uuidString
      contextFingerprint = network.fingerprint
      state.currentConfirmed = false
    }
    let roundContext = contextID
    state.pendingNetwork = network
    state.checking = true
    state.message = nil
    publish()
    let cooled = now - lastProbe >= 30 || reasons.contains("manual")
    // Duplicate notifications do not create a deferred/confirmed history oscillation.
    if !changed && !cooled && !unstable && network.path != "unsatisfied" {
      finishRound(stale: false, next: max(0.1, 30 - (now - lastProbe)), reason: "cooldown")
      return
    }
    let results: (ProbeResult, ProbeResult)
    let pendingStatus = unstable ? "notYetChecked" : "deferredCooldown"
    if network.path == "unsatisfied" || unstable || !cooled {
      let status = network.path == "unsatisfied" ? "skippedNoPath" : pendingStatus
      results = (
        .init(family: .v4, status: status, startedAt: started),
        .init(family: .v6, status: status, startedAt: started)
      )
    } else {
      lastProbe = now
      state.requests += 2
      async let a = probe.probe(.v4)
      async let b = probe.probe(.v6)
      results = await (a, b)
    }
    guard canCheck, stamp == epoch.value, !Task.isCancelled else {
      finishRound(stale: true)
      return
    }
    let after = snapshot(events?.pathStatus ?? "satisfied")
    guard stamp == epoch.value, after.fingerprint == network.fingerprint else {
      epoch.bump()
      state.currentConfirmed = false
      pending.insert("network")
      finishRound(stale: true)
      return
    }
    var observation = Observation(
      contextID: roundContext, epoch: stamp, startedAt: started, completedAt: Date(),
      triggers: Array(reasons), consistency: unstable ? "unstable" : "stable", network: network,
      v4: results.0, v6: results.1)
    if let address = observation.v4.address { observation.v4.geo = await geo.lookup(address) }
    if let address = observation.v6.address { observation.v6.geo = await geo.lookup(address) }
    if let qualityProbe, qualityConfig.enabled {
      let prevV4 = state.saved?.observation.v4
      let prevV6 = state.saved?.observation.v6
      let v4Target =
        observation.v4.status == "confirmed" ? observation.v4.address : nil
      let v6Target =
        observation.v6.status == "confirmed" ? observation.v6.address : nil
      let cachedV4 = v4Target.flatMap { reusableQuality(for: $0, previous: prevV4) }
      let cachedV6 = v6Target.flatMap { reusableQuality(for: $0, previous: prevV6) }
      if let cachedV4 { observation.v4.quality = cachedV4 }
      if let cachedV6 { observation.v6.quality = cachedV6 }
      let needV4 = v4Target != nil && cachedV4 == nil
      let needV6 = v6Target != nil && cachedV6 == nil
      if needV4 || needV6 {
        let config = qualityConfig
        state.qualityChecking = true
        publish()
        async let q4: IPQualityResult? =
          needV4 ? await qualityProbe.probe(v4Target!, config: config) : nil
        async let q6: IPQualityResult? =
          needV6 ? await qualityProbe.probe(v6Target!, config: config) : nil
        let (res4, res6) = await (q4, q6)
        state.qualityChecking = false
        if let v4Target, let res4, res4.status != "cancelled" {
          qualityCache[v4Target.text] = (res4, now)
          observation.v4.quality = res4
        }
        if let v6Target, let res6, res6.status != "cancelled" {
          qualityCache[v6Target.text] = (res6, now)
          observation.v6.quality = res6
        }
      }
    }
    guard canCheck, stamp == epoch.value, !Task.isCancelled else {
      finishRound(stale: true)
      return
    }
    do {
      let counter = epoch
      let saved = try await store.applyCheck(observation, isValid: { counter.value == stamp })
      state.saved = saved
      state.unsaved = nil
      state.rounds += 1
      state.currentConfirmed = canCheck && counter.value == stamp && !Task.isCancelled && !unstable
      if !state.currentConfirmed && canCheck { pending.insert("network") }
    } catch is CancellationError {
      finishRound(stale: true)
      return
    } catch {
      state.unsaved = observation
      round = nil
      blockStorage(error)
      return
    }
    let delay = unstable ? 2 : (!cooled ? max(0.1, 30 - (now - lastProbe)) : interval)
    finishRound(stale: false, next: delay, reason: unstable || !cooled ? "cooldown" : "timer")
  }
  private func finishRound(stale: Bool, next: TimeInterval? = nil, reason: String = "timer") {
    round = nil
    state.checking = false
    state.qualityChecking = false
    if !stale { lastFinished = now }
    publish()
    guard canCheck else { return }
    if !pending.isEmpty {
      // Do not race a scheduled quiet-period debounce with another immediate round.
      if firstEvent == nil {
        debounce?.cancel()
        debounce = Task { [weak self] in
          do {
            try await Task.sleep(for: .seconds(2))
            await self?.flushEvents()
          } catch {}
        }
      }
    } else {
      schedule(after: next ?? interval, reason: reason)
    }
  }
  private func schedule(after seconds: TimeInterval, reason: String) {
    timer?.cancel()
    timer = Task { [weak self] in
      do {
        try await Task.sleep(
          for: .seconds(max(seconds, 0.05)), tolerance: .seconds(reason == "timer" ? 30 : 0.1))
        if reason == "storageRetry" {
          await self?.retryStorage()
        } else {
          await self?.trigger(reason)
        }
      } catch {}
    }
  }
  private func invalidate() {
    epoch.bump()
    round?.cancel()
    timer?.cancel()
    debounce?.cancel()
    pending.removeAll()
    firstEvent = nil
    state.currentConfirmed = false
    state.checking = false
    state.qualityChecking = false
    state.pendingNetwork = nil
    contextFingerprint = nil
    contextID = UUID().uuidString
  }
  public func pause() async {
    guard !state.paused else { return }
    state.paused = true
    invalidate()
    unsubscribe()
    publish()
    do { try await store.marker("pause") } catch { blockStorage(error) }
  }
  public func resume() async {
    guard state.paused else { return }
    state.paused = false
    invalidate()
    do { try await store.marker("resume") } catch {
      blockStorage(error)
      return
    }
    if canCheck {
      subscribe()
      trigger("resume")
    }
    publish()
  }
  public func sleep() async {
    guard !state.sleeping else { return }
    state.sleeping = true
    invalidate()
    unsubscribe()
    publish()
    do { try await store.marker("sleep") } catch { blockStorage(error) }
  }
  public func wake() async {
    guard state.sleeping else { return }
    state.sleeping = false
    invalidate()
    do { try await store.marker("wake") } catch {
      blockStorage(error)
      return
    }
    if canCheck {
      subscribe()
      pending.insert("wake")
      networkEvent("wake")
    }
    publish()
  }
  public func retryStorage() async {
    guard state.storageError != nil, !state.stopping else { return }
    do {
      try await store.retry()
      state.storageError = nil
      state.unsaved = nil
      invalidate()
      if canCheck {
        subscribe()
        trigger("storageRecovery")
      }
      publish()
    } catch { blockStorage(error) }
  }
  public func clearHistory() async throws {
    do {
      try await store.clearHistory()
      state.saved = await store.savedState()
      publish()
    } catch {
      blockStorage(error)
      throw error
    }
  }
  public func stop() async {
    guard !state.stopping else { return }
    state.stopping = true
    invalidate()
    unsubscribe()
    publish()
    if let round { await round.value }
    self.round = nil
    do { try await store.finish() } catch {
      state.storageError = error.localizedDescription
      publish()
    }
  }
}
