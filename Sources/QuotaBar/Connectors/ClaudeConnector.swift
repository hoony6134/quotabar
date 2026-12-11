import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Claude (Pro/Max/Team) — Claude Code가 쓰는 OAuth usage 엔드포인트에서
/// 5시간 세션 / 7일 / 모델별 7일 사용률(%)을 가져온다. 비공식 엔드포인트.
///
/// 인증 모드 네 가지:
/// 1. `auto:claude-code` 센티널 — **현재 Claude Code에 로그인된 계정을 따라간다.** 매 갱신마다
///    자격증명을 실시간으로 다시 읽는다. 토큰이 만료된 것 같으면 **하이브리드로 재발급**한다:
///      (1) 저장된 refresh token으로 OAuth 토큰을 직접 갱신 (빠르고 쿼터 소모 없음)
///      (2) 실패하면 `claude` CLI를 한 번 실행해 Claude Code가 직접 갱신하게 함
///    재발급에 성공하면 회전된 토큰을 원본(파일/키체인)에 다시 써서 Claude Code와 동기화한다.
/// 2. `claude-profile:<base64 JSON>` — **고정된 로그인.** 지금 로그인된 계정의 토큰 사본을
///    QuotaBar 키체인에 보관해, Claude Code에서 다른 계정(팀 ↔ 개인)으로 전환해도 계속 조회한다.
///    만료되면 자체 refresh token으로 갱신하고 회전된 토큰은 QuotaBar 키체인에만 저장한다.
///    단, Claude Code가 아직 같은 세션(같은 refresh token)을 쓰고 있으면 거기에도 반영한다.
///    Claude Code가 같은 조직에 더 새 토큰으로 로그인돼 있으면 그 토큰을 자동으로 채택한다.
/// 3. 직접 붙여넣은 액세스 토큰 — 만료되면 401이 난다.
/// 4. claude.ai 웹 세션 쿠키(sessionKey) — 웹 API 경로.
struct ClaudeConnector: QuotaConnector {
    static let autoSentinel = "auto:claude-code"
    private static let url = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    /// Claude Code의 OAuth 설정(클라이언트 ID·엔드포인트). 하드코딩하지 않고 사용자에게 설치된
    /// Claude Code 실행파일에서 읽는다 — Anthropic이 값을 바꿔도 Claude Code 업데이트만 따라가면 된다.
    /// 감지한 값은 iCloud로 올려 Claude Code가 없는 iPhone도 같은 값으로 로그인·갱신한다.
    typealias OAuthConfig = ClaudeOAuth.Config

    private static let oauthConfigDefaultsKey = "claudeOAuthConfig"
    private static var cachedOAuthConfig: (value: OAuthConfig, fetchedAt: Date)?

    /// 1시간 캐시. 실행파일을 못 찾거나 해석에 실패하면 마지막으로 감지한 값(UserDefaults)을 쓴다.
    static func oauthConfig() -> OAuthConfig? {
        if let cached = cachedOAuthConfig, Date().timeIntervalSince(cached.fetchedAt) < 3600 {
            return cached.value
        }
        if let bin = locateClaudeBinary(), var config = parseOAuthConfig(binaryPath: bin) {
            config.cliVersion = detectCLIVersionSync()
            cachedOAuthConfig = (config, Date())
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: oauthConfigDefaultsKey)
            }
            ClaudeOAuth.publish(config)
            return config
        }
        guard let data = UserDefaults.standard.data(forKey: oauthConfigDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(OAuthConfig.self, from: data)
    }

    /// 번들 안의 운영 설정 객체 `{BASE_API_URL:"https://api.anthropic.com",…}` 근처만 잘라 해석한다.
    static func parseOAuthConfig(binaryPath: String) -> OAuthConfig? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: binaryPath), options: .alwaysMapped),
              let start = data.range(of: Data(#"BASE_API_URL:"https://api.anthropic.com""#.utf8)) else { return nil }
        let window = String(decoding: data[start.lowerBound..<min(start.lowerBound + 4000, data.endIndex)], as: UTF8.self)
        return ClaudeOAuth.parseConfig(window)
    }

    private static let missingConfigHint = "설치된 Claude Code에서 로그인 설정을 찾지 못했습니다. Claude Code를 설치(또는 업데이트)한 뒤 다시 시도하세요."
    private static var tokenUserAgent: String { ClaudeOAuth.tokenUserAgent }

    /// 자격증명을 어디서 읽었는지 — 재발급 후 같은 곳에 다시 써서 Claude Code와
    /// 토큰을 동기화하기 위함(특히 refresh token이 회전되는 경우 필수).
    enum Source {
        case file(URL)
        case keychain(service: String, account: String?)
    }

    struct Credentials {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var source: Source?
        /// 자격증명 JSON의 `subscriptionType` (예: "max", "pro") — 사용량 응답에 플랜이 없을 때의 감지 근거.
        var subscriptionType: String?
        /// 자격증명 JSON의 `rateLimitTier` (예: "default_claude_max_5x").
        var rateLimitTier: String?
    }

    func fetch(credential: String, context: ConnectorContext?) async throws -> [QuotaUpdate] {
        // OAuth 설정을 감지해 iCloud로 올려 둔다(1시간 캐시) — iPhone이 직접 로그인·조회할 때 쓴다.
        _ = Self.oauthConfig()
        // 429 직후엔 아예 네트워크를 타지 않는다 — 식지 않은 채로 계속 재시도하면
        // 오히려 차단이 계속 연장될 수 있다("시간이 지나도 안 풀린다"는 증상의 원인).
        if let until = Self.rateLimitedUntil, until > Date() {
            throw ConnectorError.hint(Self.rateLimitHint(until: until))
        }

        // Claude API(Console) 키: 구독 한도가 아니라 이번 달 API 비용을 조회한다.
        if credential.hasPrefix("sk-ant-admin") {
            return try await Self.fetchAPICost(adminKey: credential)
        }
        if credential.hasPrefix("sk-ant-api") {
            throw ConnectorError.hint("일반 API 키로는 비용을 조회할 수 없습니다. Claude Console ▸ Settings ▸ Admin keys에서 만든 Admin 키(sk-ant-admin…)를 입력하세요.")
        }

        // claude.ai 웹 세션 쿠키(sessionKey)를 붙여넣은 경우: OAuth 대신 웹 API 사용
        if Self.isWebSession(credential) {
            return try await Self.fetchViaWeb(sessionKey: Self.extractSessionKey(credential))
        }

        // 고정된 로그인(프로필) — Claude Code의 현재 로그인과 무관하게 자체 토큰으로 조회
        if ClaudeProfile.isProfile(credential) {
            guard let profile = ClaudeProfile.decode(credential) else {
                throw ConnectorError.hint("저장된 Claude 로그인 정보를 읽을 수 없습니다. 계정 설정에서 '현재 로그인에 고정'을 다시 실행하세요.")
            }
            return try await Self.fetchViaProfile(profile, context: context)
        }

        let auto = credential == Self.autoSentinel
        // 사용량 응답에는 플랜이 없을 수 있어 Claude Code 자격증명의 subscriptionType을 보조로 쓴다.
        let liveCreds = auto ? Self.detectClaudeCodeCredentials() : nil
        let credentialPlan = PlanDetection.claudePlan(organizationType: nil,
                                                      subscriptionType: liveCreds?.subscriptionType,
                                                      rateLimitTier: liveCreds?.rateLimitTier)
        let token = auto ? try await Self.autoAccessToken(forceRefresh: false) : credential
        let result = try await Self.fetchUsage(token: token)

        switch result.code {
        case 200:
            Self.rateLimitedUntil = nil
            return await Self.withIdentity(token: token,
                                           updates: try Self.parseUsage(result.data, fallbackPlan: credentialPlan),
                                           tierHint: liveCreds?.rateLimitTier)
        case 401 where auto, 403 where auto:
            // 토큰이 거부됨 → 강제 재발급(직접 OAuth → claude CLI) 후 1회 재시도.
            let freshToken = try await Self.autoAccessToken(forceRefresh: true)
            let retry = try await Self.fetchUsage(token: freshToken)
            if retry.code == 429 {
                let until = Self.cooldownDate(from: retry.response)
                Self.rateLimitedUntil = until
                throw ConnectorError.hint(Self.rateLimitHint(until: until))
            }
            guard retry.code == 200 else {
                throw ConnectorError.hint("인증 실패(\(retry.code)). 토큰을 재발급했지만 사용량 조회가 거부됐습니다. Claude Code를 한 번 실행해 로그인 상태를 확인하세요.")
            }
            Self.rateLimitedUntil = nil
            return await Self.withIdentity(token: freshToken,
                                           updates: try Self.parseUsage(retry.data, fallbackPlan: credentialPlan),
                                           tierHint: liveCreds?.rateLimitTier)
        case 401, 403:
            throw ConnectorError.hint("인증 실패(\(result.code)). 토큰이 만료됐거나 잘못되었습니다. 계정 설정에서 '자동 감지 사용'을 누르면 Claude Code 자격증명을 매번 다시 읽고 만료 시 자동 재발급합니다.")
        case 429:
            let until = Self.cooldownDate(from: result.response)
            Self.rateLimitedUntil = until
            throw ConnectorError.hint(Self.rateLimitHint(until: until))
        default:
            throw ConnectorError.network("HTTP \(result.code)")
        }
    }

    /// 429 이후 다음 자동 재시도까지 기다리는 시각(nil이면 정상 상태).
    private static var rateLimitedUntil: Date?

    /// 429 응답의 Retry-After를 읽어 다음 시도 시각을 정한다. 헤더가 없으면 5분,
    /// 있어도 최소 1분은 쉰다(너무 짧은 힌트로 인한 재요청 폭주 방지).
    private static func cooldownDate(from response: HTTPURLResponse?) -> Date {
        let minimum: TimeInterval = 60
        let fallback: TimeInterval = 300
        guard let raw = response?.value(forHTTPHeaderField: "Retry-After") else {
            return Date().addingTimeInterval(fallback)
        }
        if let seconds = TimeInterval(raw) {
            return Date().addingTimeInterval(max(seconds, minimum))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            return max(date, Date().addingTimeInterval(minimum))
        }
        return Date().addingTimeInterval(fallback)
    }

    private static func rateLimitHint(until: Date) -> String {
        let minutes = max(1, Int(ceil(until.timeIntervalSinceNow / 60)))
        return "요청이 제한되었습니다(429). 계속 재시도하면 제한이 더 길어질 수 있어 약 \(minutes)분 쉬었다가 자동으로 다시 시도합니다."
    }

    // MARK: - 브라우저 로그인 (QuotaBar 전용 토큰)

    /// `claude /login`과 같은 PKCE 흐름으로 QuotaBar만의 로그인을 새로 만든다.
    /// 별도 refresh token 계보라 Claude Code·cswap과 토큰을 공유하지 않아 서로 폐기시킬 일이 없다.
    typealias BrowserLogin = ClaudeOAuth.PendingLogin

    static func startBrowserLogin() throws -> BrowserLogin {
        guard let config = oauthConfig() else { throw ConnectorError.hint(missingConfigHint) }
        return try ClaudeOAuth.startLogin(config: config)
    }

    static func finishBrowserLogin(_ login: BrowserLogin, pasted: String) async throws -> ClaudeProfile {
        let tokens = try await ClaudeOAuth.exchange(login, pasted: pasted)
        return ClaudeProfile(accessToken: tokens.accessToken,
                             refreshToken: tokens.refreshToken,
                             expiresAt: tokens.expiresAt,
                             subscriptionType: nil,
                             rateLimitTier: nil,
                             identity: await identity(forToken: tokens.accessToken),
                             capturedAt: Date(),
                             ownLineage: true)
    }


    // MARK: - 고정된 로그인(프로필) 경로

    /// 지금 Claude Code에 로그인된 계정의 자격증명을 복사해 "고정된 로그인" 프로필을 만든다.
    /// 만료된 토큰이면 먼저 재발급하고, 어느 계정/조직인지(`/api/oauth/profile`)도 함께 기록한다.
    static func captureCurrentLogin() async throws -> ClaudeProfile {
        guard var creds = detectClaudeCodeCredentials(force: true) else {
            if liveLoginWasCleared() {
                throw ConnectorError.hint("Claude Code가 로그아웃된 상태입니다(토큰이 폐기돼 Claude Code가 지웠습니다). 터미널에서 `claude` → `/login`으로 다시 로그인한 뒤 가져오세요.")
            }
            throw ConnectorError.hint("Claude Code 자격증명을 찾지 못했습니다. 터미널에서 `claude`를 실행해 로그인돼 있는지 확인하세요.")
        }
        if (creds.expiresAt ?? .distantFuture) <= Date().addingTimeInterval(60) {
            reissueDiag = nil
            guard let fresh = await reissueToken(from: creds) else {
                throw ConnectorError.hint("Claude Code 토큰이 만료됐고 재발급에 실패했습니다. (\(reissueDiag ?? "원인 불명")) Claude Code를 한 번 실행해 로그인 상태를 갱신한 뒤 다시 시도하세요.")
            }
            creds = fresh
        }
        let identity = await identity(forToken: creds.accessToken)
        return ClaudeProfile(accessToken: creds.accessToken,
                             refreshToken: creds.refreshToken,
                             expiresAt: creds.expiresAt,
                             subscriptionType: creds.subscriptionType,
                             rateLimitTier: creds.rateLimitTier,
                             identity: identity,
                             capturedAt: Date())
    }

    /// 키체인 항목은 있는데 토큰이 비어 있는지 — refresh token이 폐기되면 Claude Code가 토큰만 지운다.
    private static func liveLoginWasCleared() -> Bool {
        guard let raw = runSecurityCLI(service: "Claude Code-credentials") else { return false }
        return raw.contains("claudeAiOauth") && parse(credentialJSON: raw) == nil
    }

    /// cswap에 저장된 계정을 "고정된 로그인"으로 가져온다 — Claude Code에서 그 계정으로 전환하지 않아도 된다.
    /// 활성 계정은 Claude Code의 현재 로그인이 원본이므로 그쪽에서 가져온다.
    static func captureSwapAccount(_ slot: SwapSlot) async throws -> ClaudeProfile {
        if slot.isActive { return try await captureCurrentLogin() }
        guard let raw = readSwapBackup(slot), var creds = parse(credentialJSON: raw) else {
            throw ConnectorError.hint("cswap 백업에서 계정 \(slot.number)의 로그인 정보를 읽지 못했습니다.")
        }
        if (creds.expiresAt ?? .distantFuture) <= Date().addingTimeInterval(60) {
            reissueDiag = nil
            guard let fresh = await refreshViaOAuth(creds) else {
                throw ConnectorError.hint("cswap 계정 \(slot.number)의 토큰이 만료됐고 갱신에 실패했습니다. (\(reissueDiag ?? "원인 불명")) `cswap switch \(slot.number)` 후 `claude`에서 `/login`으로 다시 로그인하세요.")
            }
            creds = fresh
        }
        let identity = await identity(forToken: creds.accessToken)
        let profile = ClaudeProfile(accessToken: creds.accessToken,
                                    refreshToken: creds.refreshToken,
                                    expiresAt: creds.expiresAt,
                                    subscriptionType: creds.subscriptionType,
                                    rateLimitTier: creds.rateLimitTier,
                                    identity: identity,
                                    capturedAt: Date())
        // 갱신했다면 회전된 토큰을 cswap 백업에도 반영한다.
        _ = reconcileWithSwap(profile)
        return profile
    }

    /// 현재 Claude Code 로그인이 어느 계정/조직인지 (표시용). 자격증명이 없으면 nil.
    static func currentLoginIdentity() async -> ClaudeIdentity? {
        guard let creds = detectClaudeCodeCredentials(),
              (creds.expiresAt ?? .distantFuture) > Date() else { return nil }
        return await identity(forToken: creds.accessToken)
    }

    private static func fetchViaProfile(_ stored: ClaudeProfile, context: ConnectorContext?) async throws -> [QuotaUpdate] {
        var profile = stored

        // 브라우저 로그인은 자기 계보만 쓴다 — Claude Code·cswap과 맞추는 단계는 건너뛴다.
        if profile.ownLineage != true {
        // (1) Claude Code가 같은 조직에 더 새 토큰으로 로그인돼 있으면 그 토큰을 채택한다
        //     (사용자가 이 계정으로 다시 로그인한 경우 — 오래된 사본 대신 최신 세션을 따라간다).
        if let adopted = await adoptLiveLogin(into: profile, requireNewer: true) {
            profile = adopted
            await context?.persistCredential(profile.encodedCredential)
        }

        // (1b) cswap이 이 계정을 관리하면 백업과 맞춘다 — cswap이 비활성 계정 토큰을 직접 갱신하므로
        //      더 새 토큰이 백업에 있을 수 있고, 반대로 우리가 더 새 토큰이면 백업에 반영한다.
        if let adopted = reconcileWithSwap(profile) {
            profile = adopted
            await context?.persistCredential(profile.encodedCredential)
        }
        }

        // (2) 만료(60초 전부터)면 자체 refresh token으로 갱신한다.
        if (profile.expiresAt ?? .distantFuture) <= Date().addingTimeInterval(60) {
            profile = try await refreshProfile(profile, context: context)
        }

        var result = try await fetchUsage(token: profile.accessToken)
        if result.code == 401 || result.code == 403 {
            // 토큰 거부 → 강제 갱신 후 1회 재시도.
            profile = try await refreshProfile(profile, context: context)
            result = try await fetchUsage(token: profile.accessToken)
        }

        switch result.code {
        case 200:
            rateLimitedUntil = nil
            // 계정/조직 정보가 없는 오래된 프로필은 한 번 보강해 둔다(같은 조직 판별에 필요).
            if profile.identity == nil, let identity = await identity(forToken: profile.accessToken) {
                profile.identity = identity
                await context?.persistCredential(profile.encodedCredential)
            }
            let plan = PlanDetection.claudePlan(organizationType: profile.identity?.organizationType,
                                                subscriptionType: profile.subscriptionType,
                                                rateLimitTier: profile.rateLimitTier ?? profile.identity?.rateLimitTier)
            let updates = try parseUsage(result.data, fallbackPlan: plan)
            return attach(identity: profile.identity, to: updates)
        case 401, 403 where profile.ownLineage == true:
            throw ConnectorError.hint("브라우저 로그인이 거부됐습니다(\(result.code)). 계정 설정에서 '브라우저로 로그인'을 다시 해 주세요.")
        case 401, 403:
            throw ConnectorError.hint("고정된 로그인이 거부됐습니다(\(result.code)). Claude Code에서 이 계정으로 로그인한 뒤 계정 설정에서 '현재 로그인에 고정'을 다시 누르세요.")
        case 429:
            let until = cooldownDate(from: result.response)
            rateLimitedUntil = until
            throw ConnectorError.hint(rateLimitHint(until: until))
        default:
            throw ConnectorError.network("HTTP \(result.code)")
        }
    }

    /// 프로필의 refresh token으로 토큰을 갱신하고 바로 저장한다. 갱신이 거부되면
    /// (토큰 폐기 등) 현재 Claude Code 로그인이 같은 조직일 때 그 토큰을 채택한다.
    private static func refreshProfile(_ profile: ClaudeProfile, context: ConnectorContext?) async throws -> ClaudeProfile {
        reissueDiag = nil
        lastRefreshHTTPStatus = nil
        if let previousRefresh = profile.refreshToken, !previousRefresh.isEmpty,
           let refreshed = await refreshViaOAuth(profile.credentials) {
            var updated = profile
            updated.accessToken = refreshed.accessToken
            updated.refreshToken = refreshed.refreshToken
            updated.expiresAt = refreshed.expiresAt
            if profile.ownLineage != true {
                // Claude Code가 아직 같은 세션(같은 refresh token)을 쓰고 있다면 회전된 토큰을 거기에도 반영해
                // Claude Code의 로그인이 깨지지 않게 한다. 다른 세션이면 건드리지 않는다.
                syncRotatedTokensToLiveSource(previousRefreshToken: previousRefresh, refreshed: refreshed)
                // cswap 백업에도 회전된 토큰을 반영 — 안 그러면 cswap이 폐기된 refresh token을 들고 있게 된다.
                _ = reconcileWithSwap(updated)
            }
            await context?.persistCredential(updated.encodedCredential)
            return updated
        }

        let who = profile.identity?.label ?? "이 계정"
        if profile.ownLineage == true {
            if [400, 401, 403].contains(lastRefreshHTTPStatus ?? 0) {
                throw ConnectorError.hint("브라우저 로그인(\(who))이 만료됐습니다. 계정 설정에서 '브라우저로 로그인'을 다시 해 주세요.")
            }
            throw ConnectorError.hint("브라우저 로그인(\(who)) 토큰 갱신에 실패했습니다. (\(reissueDiag ?? "원인 불명"))")
        }

        // 자체 갱신 실패 → cswap이 먼저 회전시켰을 수 있으니 백업 토큰을 채택한다.
        if var adopted = reconcileWithSwap(profile, preferBackup: true) {
            if (adopted.expiresAt ?? .distantFuture) <= Date().addingTimeInterval(60),
               let refreshed = await refreshViaOAuth(adopted.credentials) {
                adopted.accessToken = refreshed.accessToken
                adopted.refreshToken = refreshed.refreshToken
                adopted.expiresAt = refreshed.expiresAt
                _ = reconcileWithSwap(adopted)
            }
            await context?.persistCredential(adopted.encodedCredential)
            return adopted
        }

        if let adopted = await adoptLiveLogin(into: profile, requireNewer: false) {
            await context?.persistCredential(adopted.encodedCredential)
            return adopted
        }

        if profile.refreshToken?.isEmpty ?? true {
            throw ConnectorError.hint("고정된 로그인(\(who))의 토큰이 만료됐고 refresh 토큰이 없습니다. Claude Code에서 이 계정으로 로그인한 뒤 계정 설정에서 '현재 로그인에 고정'을 다시 누르세요.")
        }
        if [400, 401, 403].contains(lastRefreshHTTPStatus ?? 0) {
            throw ConnectorError.hint("고정된 로그인(\(who))이 더 이상 유효하지 않습니다(토큰이 폐기됨). Claude Code에서 이 계정으로 로그인하면 자동으로 다시 연결되고, 계정 설정의 '현재 로그인에 고정'으로도 복구할 수 있습니다.")
        }
        throw ConnectorError.hint("고정된 로그인(\(who)) 토큰 갱신에 실패했습니다. (\(reissueDiag ?? "원인 불명"))")
    }

    /// 현재 Claude Code 로그인이 프로필과 같은 조직이면 그 토큰을 프로필에 채택한다.
    /// `requireNewer`면 Claude Code 토큰의 만료가 더 늦을 때만 채택한다.
    private static func adoptLiveLogin(into profile: ClaudeProfile, requireNewer: Bool) async -> ClaudeProfile? {
        guard let live = detectClaudeCodeCredentials(force: true),
              (live.expiresAt ?? .distantFuture) > Date(),
              live.accessToken != profile.accessToken else { return nil }
        if requireNewer, let liveExpiry = live.expiresAt, let mine = profile.expiresAt, liveExpiry <= mine {
            return nil
        }
        guard let mine = profile.identity,
              let liveIdentity = await identity(forToken: live.accessToken),
              liveIdentity.sameOrganization(as: mine) else { return nil }
        var updated = profile
        updated.accessToken = live.accessToken
        updated.refreshToken = live.refreshToken ?? profile.refreshToken
        updated.expiresAt = live.expiresAt
        updated.subscriptionType = live.subscriptionType ?? profile.subscriptionType
        updated.rateLimitTier = live.rateLimitTier ?? profile.rateLimitTier
        updated.identity = liveIdentity
        return updated
    }

    /// 프로필이 회전시킨 토큰을, Claude Code가 아직 같은 refresh token을 쓰고 있을 때만 원본에 반영한다.
    private static func syncRotatedTokensToLiveSource(previousRefreshToken: String, refreshed: Credentials) {
        guard let live = detectClaudeCodeCredentials(force: true),
              live.refreshToken == previousRefreshToken,
              live.source != nil else { return }
        var synced = live
        synced.accessToken = refreshed.accessToken
        synced.refreshToken = refreshed.refreshToken
        synced.expiresAt = refreshed.expiresAt
        persist(synced)
        cachedCredentials = (synced, Date())
    }

    // MARK: - 계정/조직 식별 (/api/oauth/profile)

    private static var identityCache: [String: (value: ClaudeIdentity, fetchedAt: Date)] = [:]
    private static let identityLock = NSLock()

    /// 토큰이 어느 계정/조직의 것인지 조회한다. 토큰별로 하루 캐시하므로 네트워크 호출은 토큰이 바뀔 때만 일어난다.
    static func identity(forToken token: String) async -> ClaudeIdentity? {
        let key = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let cached = cachedIdentity(key)
        if let cached, Date().timeIntervalSince(cached.fetchedAt) < 86400 {
            return cached.value
        }
        let userAgent = await detectedUserAgent()
        guard let result = try? await HTTP.getWithResponse(profileURL, headers: [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": userAgent,
            "Accept": "application/json",
        ]), result.code == 200,
              let json = try? JSONSerialization.jsonObject(with: result.data) as? [String: Any]
        else { return cached?.value }

        let account = json["account"] as? [String: Any]
        let organization = json["organization"] as? [String: Any]
        let identity = ClaudeIdentity(
            accountUUID: account?["uuid"] as? String,
            organizationUUID: organization?["uuid"] as? String,
            email: (account?["email"] as? String) ?? (account?["email_address"] as? String),
            organizationName: organization?["name"] as? String,
            organizationType: organization?["organization_type"] as? String,
            rateLimitTier: organization?["rate_limit_tier"] as? String)
        guard identity.organizationUUID != nil || identity.email != nil else { return cached?.value }
        storeIdentity(identity, key: key)
        return identity
    }

    private static func cachedIdentity(_ key: String) -> (value: ClaudeIdentity, fetchedAt: Date)? {
        identityLock.lock(); defer { identityLock.unlock() }
        return identityCache[key]
    }

    private static func storeIdentity(_ identity: ClaudeIdentity, key: String) {
        identityLock.lock(); defer { identityLock.unlock() }
        identityCache[key] = (identity, Date())
    }

    private static func withIdentity(token: String, updates: [QuotaUpdate], tierHint: String?) async -> [QuotaUpdate] {
        guard let identity = await identity(forToken: token) else { return updates }
        // 조직 종류를 알면 플랜 배지를 더 정확히 (예: "Team", "Max 5x").
        var result = updates
        if let plan = PlanDetection.claudePlan(organizationType: identity.organizationType,
                                               subscriptionType: nil,
                                               rateLimitTier: tierHint ?? identity.rateLimitTier) {
            for i in result.indices { result[i].planName = plan }
        }
        return attach(identity: identity, to: result)
    }

    private static func attach(identity: ClaudeIdentity?, to updates: [QuotaUpdate]) -> [QuotaUpdate] {
        guard let identity else { return updates }
        var result = updates
        for i in result.indices { result[i].accountIdentity = identity.label }
        return result
    }

    // MARK: - 토큰 해석 / 하이브리드 재발급

    /// auto 모드에서 쓸 유효한 access token을 돌려준다.
    /// 토큰이 만료됐거나 `forceRefresh`면 하이브리드 재발급을 시도한다.
    private static func autoAccessToken(forceRefresh: Bool) async throws -> String {
        guard let creds = detectClaudeCodeCredentials(force: forceRefresh) else {
            throw ConnectorError.hint("Claude Code 자격증명을 찾지 못했습니다. Claude Code에 로그인돼 있는지 확인하세요.")
        }

        // 만료 60초 전이면 만료로 간주(시계 오차/네트워크 지연 대비).
        let expired = (creds.expiresAt ?? .distantFuture) <= Date().addingTimeInterval(60)

        if !forceRefresh && !expired {
            return creds.accessToken
        }

        // 만료됐는데 refresh token까지 비어 있으면 갱신이 원천 불가 → 재로그인 안내.
        // (Claude Code 자격증명 자체가 만료/손상된 상태. QuotaBar가 고칠 수 없음.)
        let hasRefresh = !((creds.refreshToken ?? "").isEmpty)
        if expired && !hasRefresh {
            throw ConnectorError.hint("Claude Code 로그인이 만료됐습니다(저장된 토큰 만료 + refresh 토큰 없음). 터미널에서 `claude` 실행 → `/login`으로 다시 로그인하면 해결됩니다.")
        }

        reissueDiag = nil
        if let refreshed = await reissueToken(from: creds) {
            return refreshed.accessToken
        }

        // 재발급 실패: 토큰이 아직 유효하면 일단 그걸로 시도(호출부가 최종 에러 처리).
        if !expired {
            return creds.accessToken
        }
        throw ConnectorError.hint("Claude Code 토큰 재발급에 실패했습니다. (\(reissueDiag ?? "원인 불명")) Claude Code를 한 번 실행해 로그인 상태를 갱신하세요.")
    }

    /// 하이브리드 재발급:
    /// 1) 저장된 refresh token으로 OAuth 토큰을 직접 갱신 (빠름, 쿼터 소모 없음)
    /// 2) 실패하면 `claude` CLI를 한 번 실행해 Claude Code가 직접 갱신하게 함
    /// 성공하면 회전된 토큰을 원본(파일/키체인)에 다시 쓰고 메모리 캐시도 갱신한다.
    private static func reissueToken(from creds: Credentials) async -> Credentials? {
        // 1) OAuth 직접 갱신 — 항상 최신 refresh token으로 시도(Claude Code와의 회전 경합 최소화).
        let latest = detectClaudeCodeCredentials(force: true) ?? creds
        if let refreshed = await refreshViaOAuth(latest) {
            persist(refreshed)                  // 회전된 refresh token을 원본에 반영(중요).
            cachedCredentials = (refreshed, Date())
            return refreshed
        }
        // 폐기된 refresh token이면 claude CLI도 같은 토큰으로 갱신하다 실패할 뿐이다 —
        // 매 갱신 주기마다 CLI를 띄워 요청을 늘리지 말고 재로그인을 안내한다.
        if isDeadRefreshToken(latest.refreshToken) || isTokenEndpointCoolingDown {
            return nil
        }
        // 2) claude CLI 폴백 — Claude Code가 스스로 갱신/저장하게 한다.
        if await runClaudeCodeRefresh() {
            cachedCredentials = nil             // 디스크/키체인이 바뀌었으니 캐시 무효화.
            if let fresh = detectClaudeCodeCredentials(force: true),
               (fresh.expiresAt ?? .distantFuture) > Date() {
                return fresh
            }
            appendDiag("claude CLI 실행 후에도 유효한 토큰을 못 읽음")
        } else {
            appendDiag(locateClaudeBinary() == nil ? "claude 실행파일을 찾지 못함" : "claude CLI 실행 실패")
        }
        return nil
    }

    /// 재발급 실패 원인 진단(사용자 안내 메시지에 노출).
    private static var reissueDiag: String?
    /// 마지막 OAuth 갱신 요청의 HTTP 상태 (400/401이면 refresh token이 폐기된 것).
    private static var lastRefreshHTTPStatus: Int?
    private static func appendDiag(_ msg: String) {
        reissueDiag = reissueDiag.map { $0 + "; " + msg } ?? msg
    }

    /// 토큰 엔드포인트가 거부한(폐기된) refresh token의 해시. 같은 토큰으로 다시 요청하지 않는다 —
    /// 죽은 토큰으로 매 주기 재시도하면 요청만 쌓여 429를 부른다. 재로그인하면 토큰이 바뀌어 자연히 풀린다.
    private static var deadRefreshTokens: Set<String> = []
    /// 토큰 엔드포인트가 429를 준 뒤 다시 요청하지 않을 시각.
    private static var tokenEndpointCooldownUntil: Date?
    private static let refreshStateLock = NSLock()

    private static func refreshTokenKey(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDeadRefreshToken(_ token: String?) -> Bool {
        guard let token, !token.isEmpty else { return false }
        refreshStateLock.lock(); defer { refreshStateLock.unlock() }
        return deadRefreshTokens.contains(refreshTokenKey(token))
    }

    private static func markDeadRefreshToken(_ token: String) {
        refreshStateLock.lock(); defer { refreshStateLock.unlock() }
        deadRefreshTokens.insert(refreshTokenKey(token))
    }

    private static var isTokenEndpointCoolingDown: Bool {
        refreshStateLock.lock(); defer { refreshStateLock.unlock() }
        return (tokenEndpointCooldownUntil ?? .distantPast) > Date()
    }

    /// refresh token으로 OAuth 토큰을 직접 갱신한다. 실패하면 nil.
    private static func refreshViaOAuth(_ creds: Credentials) async -> Credentials? {
        guard let refreshToken = creds.refreshToken, !refreshToken.isEmpty else {
            appendDiag("refresh token이 자격증명에 없음")
            return nil
        }
        if isDeadRefreshToken(refreshToken) {
            lastRefreshHTTPStatus = 400
            appendDiag("이미 거부된 refresh token(재로그인 필요)")
            return nil
        }
        if isTokenEndpointCoolingDown {
            appendDiag("토큰 갱신 요청 제한(429) — 잠시 후 다시 시도")
            return nil
        }
        guard let config = oauthConfig() else {
            appendDiag(missingConfigHint)
            return nil
        }
        let body: [String: Any] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": config.clientID,
        ]
        guard let (data, code) = try? await HTTP.post(config.tokenURL,
                  headers: ["User-Agent": tokenUserAgent, "Accept": "application/json"],
                  jsonBody: body) else {
            appendDiag("OAuth 갱신 요청 실패(네트워크)")
            return nil
        }
        lastRefreshHTTPStatus = code
        // 서버가 grant 자체를 거부했을 때(RFC 6749 `invalid_grant`)만 죽은 토큰으로 본다 —
        // 다른 4xx(일시 오류, client_id 거부 등)까지 죽었다고 보면 살아 있는 로그인을 버리게 된다.
        let oauthError = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        if [400, 401, 403].contains(code), oauthError == "invalid_grant" {
            markDeadRefreshToken(refreshToken)
        } else if code == 429 {
            refreshStateLock.lock()
            tokenEndpointCooldownUntil = Date().addingTimeInterval(600)
            refreshStateLock.unlock()
        }
        guard code == 200 else {
            let snippet = String(data: data.prefix(180), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            appendDiag("OAuth 갱신 거부(HTTP \(code)) \(snippet)")
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = (json["access_token"] as? String) ?? (json["accessToken"] as? String),
              !access.isEmpty else {
            appendDiag("OAuth 응답에 access_token 없음")
            return nil
        }

        var updated = creds
        updated.accessToken = access
        // refresh token은 회전될 수 있다 — 새 값이 오면 교체, 없으면 기존 유지.
        updated.refreshToken = (json["refresh_token"] as? String)
            ?? (json["refreshToken"] as? String)
            ?? creds.refreshToken
        updated.expiresAt = expiry(from: json) ?? creds.expiresAt
        return updated
    }

    private static func expiry(from json: [String: Any]) -> Date? { ClaudeOAuth.expiry(from: json) }

    private static func fetchUsage(token: String) async throws -> (data: Data, code: Int, response: HTTPURLResponse?) {
        // User-Agent가 실제 설치된 Claude Code 버전과 어긋나면 공격적으로 429가 떨어진다.
        // 버전을 하드코딩하지 않고 `claude --version`으로 매번 자동 감지한다(1시간 캐시).
        let userAgent = await detectedUserAgent()
        return try await HTTP.getWithResponse(Self.url, headers: [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": userAgent,
            "Accept": "application/json",
        ])
    }

    private static var cachedCLIVersion: (value: String, fetchedAt: Date)?

    /// 로컬 Claude Code CLI의 실제 버전을 감지해 "claude-code/x.y.z" 형태로 반환한다.
    /// 감지에 실패하면 마지막으로 알려진 값, 그마저 없으면 예전 하드코딩값으로 폴백한다.
    private static func detectedUserAgent() async -> String {
        let fallback = "claude-code/2.0.0"
        if let cached = cachedCLIVersion, Date().timeIntervalSince(cached.fetchedAt) < 3600 {
            return "claude-code/\(cached.value)"
        }
        let version = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: detectCLIVersionSync())
            }
        }
        guard let version else {
            return cachedCLIVersion.map { "claude-code/\($0.value)" } ?? fallback
        }
        cachedCLIVersion = (version, Date())
        return "claude-code/\(version)"
    }

    private static func detectCLIVersionSync() -> String? {
        guard let bin = locateClaudeBinary() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8),
              let match = output.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression)
        else { return nil }
        return String(output[match])
    }

    private static func parseUsage(_ data: Data, fallbackPlan: String? = nil) throws -> [QuotaUpdate] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConnectorError.schemaChanged("JSON 아님")
        }

        let plan = PlanDetection.from(json: json) ?? fallbackPlan
        // 윈도우 해석은 iPhone 직접 조회와 공유한다 (Shared/ClaudeOAuth.swift).
        let updates = ClaudeOAuth.parseUsageWindows(json).map {
            QuotaUpdate(key: $0.key, name: $0.name, used: $0.percent, cap: 100, unit: "%",
                        resetsAt: $0.resetsAt, planName: plan)
        }
        guard !updates.isEmpty else {
            throw ConnectorError.schemaChanged("five_hour/seven_day 필드 없음")
        }
        return updates
    }

    // MARK: - Claude API 비용 (Admin 키)

    static let apiCostKey = "api_cost_month"

    /// 이번 달(UTC) 누적 API 비용을 Usage and Cost Analytics API에서 읽는다.
    /// 월 지출 상한은 Console 조직용 조회 API가 없어 cap을 보내지 않는다 — 사용자가 계정 설정에서 입력한 값이 유지된다.
    private static func fetchAPICost(adminKey: String) async throws -> [QuotaUpdate] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let monthStart = utc.date(from: utc.dateComponents([.year, .month], from: Date()))!
        var components = URLComponents(string: "https://api.anthropic.com/v1/organizations/analytics/cost")!
        // group_by가 없으면 기간 전체가 한 행으로 온다.
        components.queryItems = [URLQueryItem(name: "starting_at", value: ISO8601DateFormatter().string(from: monthStart))]
        let (data, code) = try await HTTP.get(components.url!, headers: [
            "x-api-key": adminKey,
            "anthropic-version": "2026-10-21",
            "anthropic-beta": "analytics-usage-cost-2026-08-24",
            "Accept": "application/json",
        ])
        switch code {
        case 200: break
        case 401, 403:
            throw ConnectorError.hint("Admin 키가 거부됐습니다(\(code)). 키가 폐기됐거나 조직 관리자 권한이 없습니다.")
        case 429: throw ConnectorError.rateLimited
        default: throw ConnectorError.network("HTTP \(code)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = json["data"] as? [[String: Any]] else {
            throw ConnectorError.schemaChanged("analytics/cost 응답에 data 없음")
        }
        // amount는 센트 단위 소수 문자열("41280.000000" = $412.80). 데이터가 아직 없으면 빈 배열 → $0.
        let cents = rows.reduce(0.0) { sum, row in
            sum + (Double((row["cost"] as? [String: Any])?["amount"] as? String ?? "") ?? 0)
        }
        return [QuotaUpdate(key: apiCostKey, name: "API 비용 (이번 달)",
                            used: cents.rounded() / 100, cap: nil, unit: "$",
                            resetsAt: utc.date(byAdding: .month, value: 1, to: monthStart),
                            planName: "API")]
    }

    // MARK: - 웹 세션(sessionKey) 경로

    private static func isWebSession(_ credential: String) -> Bool {
        credential.hasPrefix("sessionKey=") || credential.hasPrefix("sk-ant-sid")
    }

    private static func extractSessionKey(_ credential: String) -> String {
        if let range = credential.range(of: "sessionKey=") {
            let rest = credential[range.upperBound...]
            return String(rest.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces)
        }
        return credential.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// claude.ai 웹 API: /api/organizations → /api/organizations/{id}/usage.
    /// (OAuth 토큰에 user:profile 스코프가 없거나 CLI 로그인이 없을 때의 대안)
    private static func fetchViaWeb(sessionKey: String) async throws -> [QuotaUpdate] {
        let headers = [
            "Cookie": "sessionKey=\(sessionKey)",
            "Accept": "application/json",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        ]
        let (orgData, orgCode) = try await HTTP.get(URL(string: "https://claude.ai/api/organizations")!,
                                                   headers: headers)
        switch orgCode {
        case 200: break
        case 401, 403:
            throw ConnectorError.hint("claude.ai 세션이 만료됐거나 Cloudflare 확인이 필요합니다(\(orgCode)). 브라우저에서 claude.ai에 다시 로그인한 뒤 sessionKey를 새로 복사하세요.")
        case 429: throw ConnectorError.rateLimited
        default: throw ConnectorError.network("HTTP \(orgCode)")
        }
        guard let orgs = try? JSONSerialization.jsonObject(with: orgData) as? [[String: Any]],
              let org = orgs.first(where: { ($0["uuid"] as? String) != nil }),
              let orgID = org["uuid"] as? String else {
            throw ConnectorError.schemaChanged("organizations 응답에 uuid 없음")
        }
        guard let url = URL(string: "https://claude.ai/api/organizations/\(orgID)/usage") else {
            throw ConnectorError.network("URL 오류")
        }
        let (data, code) = try await HTTP.get(url, headers: headers)
        guard code == 200 else {
            if code == 429 { throw ConnectorError.rateLimited }
            throw ConnectorError.network("HTTP \(code)")
        }
        var updates = try parseUsage(data)
        if let name = org["name"] as? String, !name.isEmpty {
            for i in updates.indices { updates[i].accountIdentity = "claude.ai 세션 · \(name)" }
        }
        return updates
    }

    // MARK: - 새 토큰 영속화 (Claude Code와 동기화)

    /// 재발급된 자격증명을 읽어온 원본에 다시 쓴다.
    /// refresh token이 회전되는 경우, 이걸 안 하면 다음번에 Claude Code 자신의
    /// 토큰 갱신이 깨질 수 있으므로 반드시 동기화한다. (best-effort)
    private static func persist(_ creds: Credentials) {
        guard let source = creds.source else { return }
        switch source {
        case .file(let url):
            persistToFile(creds, url: url)
        case .keychain(let service, let account):
            persistToKeychain(creds, service: service, account: account)
        }
    }

    private static func persistToFile(_ creds: Credentials, url: URL) {
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let data = raw.data(using: .utf8),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if var oauth = json["claudeAiOauth"] as? [String: Any] {
            applyTokens(to: &oauth, from: creds)
            json["claudeAiOauth"] = oauth
        } else {
            applyTokens(to: &json, from: creds)
        }

        guard let out = try? JSONSerialization.data(withJSONObject: json,
                  options: [.prettyPrinted, .sortedKeys]) else { return }
        try? out.write(to: url, options: [.atomic])
    }

    private static func persistToKeychain(_ creds: Credentials, service: String, account: String?) {
        // 기존 키체인 JSON을 읽어 토큰만 갱신해 다시 저장(추가 필드/구조 보존).
        guard let raw = runSecurityCLI(service: service),
              let data = raw.data(using: .utf8),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if var oauth = json["claudeAiOauth"] as? [String: Any] {
            applyTokens(to: &oauth, from: creds)
            json["claudeAiOauth"] = oauth
        } else {
            applyTokens(to: &json, from: creds)
        }

        guard let out = try? JSONSerialization.data(withJSONObject: json),
              let outStr = String(data: out, encoding: .utf8) else { return }

        // 업데이트는 service+account로 항목을 식별한다. account를 모르는 채로 저장하면
        // 빈 account의 '다른' 항목을 새로 만들어 Claude Code의 항목과 충돌할 수 있으므로,
        // 식별 불가 시 키체인은 건드리지 않는다(파일 쪽은 이미 갱신됨).
        guard let acct = (account ?? keychainAccount(service: service)), !acct.isEmpty else { return }
        Keychain.writeGenericPassword(service: service, account: acct, value: outStr)
    }

    /// 존재하는 키 스타일(camelCase / snake_case)을 보존하며 토큰 필드를 갱신.
    private static func applyTokens(to dict: inout [String: Any], from creds: Credentials) {
        let accessKey = dict["access_token"] != nil ? "access_token" : "accessToken"
        dict[accessKey] = creds.accessToken

        if let refresh = creds.refreshToken {
            let refreshKey = dict["refresh_token"] != nil ? "refresh_token" : "refreshToken"
            dict[refreshKey] = refresh
        }
        if let expiresAt = creds.expiresAt {
            if dict["expires_at"] != nil {
                dict["expires_at"] = Int(expiresAt.timeIntervalSince1970)         // 초
            } else {
                dict["expiresAt"] = Int(expiresAt.timeIntervalSince1970 * 1000)   // ms (Claude Code 표준)
            }
        }
    }

    // MARK: - claude CLI 폴백

    /// `claude` 실행파일을 찾아 비대화식으로 한 번 실행한다.
    /// Claude Code가 인증 초기화 중 만료 토큰을 자동 갱신·저장하므로, 실행 후
    /// 파일/키체인을 다시 읽으면 새 토큰을 얻을 수 있다.
    private static func runClaudeCodeRefresh() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runClaudeCodeRefreshSync())
            }
        }
    }

    private static func runClaudeCodeRefreshSync() -> Bool {
        guard let bin = locateClaudeBinary() else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        // 짧은 비대화식 호출: Claude Code가 인증 초기화 중 만료 토큰을 갱신한다.
        process.arguments = ["-p", "ping", "--max-turns", "1"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        // 워치독: 90초가 넘으면 강제 종료(그 시점이면 토큰 갱신은 이미 끝났을 것).
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        return true
    }

    private static func locateClaudeBinary() -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.claude/local/claude",
            "\(home)/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.bun/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "/usr/bin/claude",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return whichClaude()
    }

    /// 로그인 셸을 통해 PATH에서 claude를 찾는다(GUI 앱은 셸 PATH를 안 물려받음).
    private static func whichClaude() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc", "command -v claude"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // 로그인 셸 초기화가 멈추면(rc 파일의 대화식 프롬프트 등) 갱신 전체가 걸리므로 10초로 제한한다.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let path = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let path, !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    // MARK: - Claude Code 자격증명 감지

    /// ~/.claude/.credentials.json 등을 먼저 읽고, 없으면 키체인을 UI 없이 조회한다.
    /// 만료된 자격증명도 (refresh token 확보를 위해) 반환하되, 캐시는 유효한 것만 한다.
    /// 결과는 최대 10분간 메모리에 캐시한다.
    private static var cachedCredentials: (value: Credentials, fetchedAt: Date)?

    static func detectClaudeCodeCredentials(force: Bool = false) -> Credentials? {
        if !force, let cached = cachedCredentials,
           Date().timeIntervalSince(cached.fetchedAt) < 600,
           (cached.value.expiresAt ?? .distantFuture) > Date() {
            return cached.value
        }
        let creds = freshestCredentials()
        if let creds, (creds.expiresAt ?? .distantFuture) > Date() {
            cachedCredentials = (creds, Date())   // 유효한 자격증명만 캐시.
        }
        return creds
    }

    /// 파일·키체인의 모든 후보 중 가장 최신(만료가 가장 늦은) 자격증명을 고른다.
    /// 파일에 유효한 토큰이 있으면 키체인은 건드리지 않는다(불필요한 키체인 프롬프트 방지).
    /// 파일이 없거나 모두 만료된 경우에만 키체인까지 포함해, **만료된 파일 토큰이
    /// 키체인의 최신 토큰을 가리는 문제**를 막는다.
    private static func freshestCredentials() -> Credentials? {
        let now = Date()
        let fileCands = fileCredentialCandidates()
        if let validFile = latest(of: fileCands.filter({ ($0.expiresAt ?? .distantFuture) > now })) {
            return validFile
        }
        var all = fileCands
        all.append(contentsOf: keychainCredentialCandidates())
        guard !all.isEmpty else { return nil }
        let valid = all.filter { ($0.expiresAt ?? .distantFuture) > now }
        return latest(of: valid.isEmpty ? all : valid)
    }

    /// expiresAt이 가장 늦은 자격증명(없으면 nil). nil 만료는 무한대로 간주.
    private static func latest(of creds: [Credentials]) -> Credentials? {
        creds.max { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }

    private static func fileCredentialCandidates() -> [Credentials] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var files = [
            home.appendingPathComponent(".claude/.credentials.json"),
            home.appendingPathComponent(".config/claude/credentials.json"),
        ]
        // CLAUDE_CONFIG_DIR로 설정 폴더를 바꿔 쓰는 경우(계정별 폴더 분리) — GUI 앱은 셸 환경을 못 받지만
        // launchctl/plist로 넘겨준 값이 있으면 존중한다.
        if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            files.insert(URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
                            .appendingPathComponent(".credentials.json"), at: 0)
        }
        var out: [Credentials] = []
        for path in files {
            if let raw = try? String(contentsOf: path, encoding: .utf8),
               var creds = parse(credentialJSON: raw) {
                creds.source = .file(path)
                out.append(creds)
            }
        }
        return out
    }

    private static func keychainCredentialCandidates() -> [Credentials] {
        let services = [
            "Claude Code-credentials",
            "Claude Code",
            "claude-code",
        ]
        var out: [Credentials] = []
        for service in services {
            // security CLI 우선 — Claude Code가 `/usr/bin/security`로 항목을 만들어 ACL이 그 바이너리를 믿는다.
            // 네이티브 API로 먼저 읽으면 QuotaBar 이름으로 승인 창이 뜨고, Claude Code가 항목을 다시 쓸 때마다 반복된다.
            let raw = runSecurityCLI(service: service) ?? keychainRawViaAPI(service: service)
            if let raw, var creds = parse(credentialJSON: raw) {
                // account는 갱신 저장 때만 필요 → 그때 조회(불필요한 키체인 프롬프트 방지).
                creds.source = .keychain(service: service, account: nil)
                out.append(creds)
            }
        }
        return out
    }

    /// Security 프레임워크로 키체인 generic password를 직접 읽는다.
    /// 다른 앱(Claude Code)이 만든 ACL 제한 항목이면 첫 읽기에서 사용자 승인 창이 뜨고,
    /// '항상 허용'을 누르면 QuotaBar가 항목 ACL에 추가돼 이후엔 조용히 읽힌다.
    private static func keychainRawViaAPI(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty
        else { return nil }
        return str
    }

    private static func runSecurityCLI(service: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let output = String(data: data, encoding: .utf8) {
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        } catch {
            // ignore
        }
        return nil
    }

    /// 키체인 항목의 account 속성을 읽는다(갱신 저장 시 업데이트 대상 식별용).
    private static func keychainAccount(service: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-g"]
        let errPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        // 예) "acct"<blob>="user@example.com"
        for line in text.split(separator: "\n") where line.contains("\"acct\"") {
            if let r = line.range(of: "=\"") {
                let after = line[r.upperBound...]
                if let end = after.firstIndex(of: "\"") {
                    let acct = String(after[..<end])
                    if !acct.isEmpty { return acct }
                }
            }
        }
        return nil
    }

    private static func parse(credentialJSON raw: String) -> Credentials? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let oauth = (json["claudeAiOauth"] as? [String: Any]) ?? json
        guard let token = (oauth["accessToken"] as? String)
            ?? (oauth["access_token"] as? String),
              !token.isEmpty
        else { return nil }
        let refresh = (oauth["refreshToken"] as? String) ?? (oauth["refresh_token"] as? String)
        let subscription = (oauth["subscriptionType"] as? String) ?? (oauth["subscription_type"] as? String)
        let tier = (oauth["rateLimitTier"] as? String) ?? (oauth["rate_limit_tier"] as? String)
        var expiresAt: Date?
        if let ms = (oauth["expiresAt"] as? NSNumber)?.doubleValue, ms > 0 {
            expiresAt = Date(timeIntervalSince1970: ms / 1000.0)
        } else if let seconds = (oauth["expires_at"] as? NSNumber)?.doubleValue, seconds > 0 {
            expiresAt = Date(timeIntervalSince1970: seconds)
        }
        return Credentials(accessToken: token, refreshToken: refresh,
                           expiresAt: expiresAt, source: nil,
                           subscriptionType: subscription, rateLimitTier: tier)
    }
}

// MARK: - claude-swap(cswap) 백업 연동

/// cswap(claude-swap)은 계정별 Claude Code 로그인 사본을 `~/.claude-swap-backup`(인덱스)과
/// 키체인 `claude-swap` / `account-<번호>-<이메일>`(또는 `.creds-<번호>-<이메일>.enc` 파일)에 보관하고,
/// 비활성 계정의 토큰을 스스로 갱신한다. 고정된 로그인도 같은 refresh token 계보를 쓰므로
/// 둘이 따로 갱신하면 서로의 refresh token을 폐기시켜 동기화가 끊긴다.
/// 그래서 같은 계정의 cswap 백업과 프로필 중 **더 늦게 발급된(만료가 늦은) 쪽**으로 양방향 맞춘다.
extension ClaudeConnector {
    struct SwapSlot: Identifiable {
        var id: String { number }
        var number: String
        var email: String
        var accountUUID: String?
        var organizationUUID: String?
        var isActive: Bool

        var organizationName: String?

        var keychainAccount: String { "account-\(number)-\(email)" }
        var menuLabel: String {
            var text = "\(number): \(email)"
            if let organizationName, !organizationName.isEmpty { text += " [\(organizationName)]" }
            return isActive ? text + " (활성)" : text
        }
        var encURL: URL {
            ClaudeConnector.swapBaseDir.appendingPathComponent("credentials/.creds-\(number)-\(email).enc")
        }
    }

    static let swapService = "claude-swap"
    static var swapBaseDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude-swap-backup")
    }

    /// `sequence.json`에 등록된 cswap 계정 목록. cswap이 없으면 빈 배열.
    static func swapSlots() -> [SwapSlot] {
        let url = swapBaseDir.appendingPathComponent("sequence.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = json["accounts"] as? [String: Any] else { return [] }
        let active = (json["activeAccountNumber"] as? NSNumber)?.stringValue
        return accounts.compactMap { number, value in
            guard let info = value as? [String: Any],
                  let email = info["email"] as? String, !email.isEmpty else { return nil }
            return SwapSlot(number: number, email: email,
                            accountUUID: info["uuid"] as? String,
                            organizationUUID: info["organizationUuid"] as? String,
                            isActive: number == active,
                            organizationName: info["organizationName"] as? String)
        }
        .sorted { (Int($0.number) ?? 0) < (Int($1.number) ?? 0) }
    }

    /// 프로필과 같은 계정·조직의 cswap 슬롯.
    static func swapSlot(for identity: ClaudeIdentity?) -> SwapSlot? {
        guard let identity, let org = identity.organizationUUID, !org.isEmpty else { return nil }
        return swapSlots().first { slot in
            guard slot.organizationUUID == org else { return false }
            if let a = slot.accountUUID, let b = identity.accountUUID, !a.isEmpty, !b.isEmpty { return a == b }
            if let email = identity.email, !email.isEmpty {
                return slot.email.caseInsensitiveCompare(email) == .orderedSame
            }
            return true
        }
    }

    /// 슬롯 백업의 원본 JSON. cswap과 같게 `.enc` 파일이 있으면 그쪽이 우선이다.
    private static func readSwapBackup(_ slot: SwapSlot) -> String? {
        if let encoded = try? String(contentsOf: slot.encURL, encoding: .utf8),
           let data = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
           let raw = String(data: data, encoding: .utf8), !raw.isEmpty {
            return raw
        }
        // cswap은 `/usr/bin/security`로 항목을 만들므로 같은 바이너리로 읽어야 키체인 승인 창이 뜨지 않는다.
        let output = runSecurity(["find-generic-password", "-a", slot.keychainAccount, "-s", swapService, "-w"])
        return output?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private static func writeSwapBackup(_ slot: SwapSlot, raw: String) {
        if FileManager.default.fileExists(atPath: slot.encURL.path) {
            let data = Data(raw.utf8).base64EncodedString().data(using: .utf8) ?? Data()
            try? data.write(to: slot.encURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: slot.encURL.path)
            return
        }
        // 토큰이 프로세스 인자로 노출되지 않게 `security -i`의 stdin으로 넘긴다(cswap/Claude Code와 같은 방식).
        let hex = Data(raw.utf8).map { String(format: "%02x", $0) }.joined()
        let command = "add-generic-password -U -a \"\(slot.keychainAccount)\" -s \"\(swapService)\" -X \(hex)\n"
        guard command.utf8.count < 4032 else { return }
        _ = runSecurity(["-i"], stdin: command)
    }

    @discardableResult
    private static func runSecurity(_ arguments: [String], stdin: String? = nil) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        let input = Pipe()
        if stdin != nil { process.standardInput = input }
        do {
            try process.run()
            if let stdin {
                input.fileHandleForWriting.write(Data(stdin.utf8))
                try? input.fileHandleForWriting.close()
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    /// 프로필과 같은 계정의 cswap 백업을 맞춘다.
    /// - 백업이 더 새 토큰이면(cswap이 갱신했거나 다시 로그인함) 그걸 채택해 돌려준다.
    /// - 프로필이 더 새 토큰이면 백업에 써서 cswap이 폐기된 refresh token을 들고 있지 않게 한다.
    /// - `preferBackup`이면(자체 갱신 실패 시) 만료와 상관없이 다른 토큰이면 채택한다.
    /// 활성 슬롯은 Claude Code의 현재 로그인이 원본이므로 건드리지 않는다(`adoptLiveLogin`이 담당).
    static func reconcileWithSwap(_ profile: ClaudeProfile, preferBackup: Bool = false) -> ClaudeProfile? {
        guard let slot = swapSlot(for: profile.identity), !slot.isActive,
              let raw = readSwapBackup(slot),
              let backup = parse(credentialJSON: raw) else { return nil }
        guard backup.accessToken != profile.accessToken else { return nil }

        let backupExpiry = backup.expiresAt ?? .distantPast
        let mineExpiry = profile.expiresAt ?? .distantPast
        if preferBackup || backupExpiry > mineExpiry {
            guard preferBackup || backupExpiry > Date() || !(backup.refreshToken ?? "").isEmpty else { return nil }
            var updated = profile
            updated.accessToken = backup.accessToken
            updated.refreshToken = backup.refreshToken ?? profile.refreshToken
            updated.expiresAt = backup.expiresAt
            updated.subscriptionType = backup.subscriptionType ?? profile.subscriptionType
            updated.rateLimitTier = backup.rateLimitTier ?? profile.rateLimitTier
            return updated
        }

        // 프로필 쪽이 더 최근 발급 → cswap 백업에 반영(나머지 필드는 보존).
        guard let data = raw.data(using: .utf8),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if var oauth = json["claudeAiOauth"] as? [String: Any] {
            applyTokens(to: &oauth, from: profile.credentials)
            json["claudeAiOauth"] = oauth
        } else {
            applyTokens(to: &json, from: profile.credentials)
        }
        if let out = try? JSONSerialization.data(withJSONObject: json),
           let outStr = String(data: out, encoding: .utf8) {
            writeSwapBackup(slot, raw: outStr)
        }
        return nil
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 계정/조직 식별 정보

/// `/api/oauth/profile`에서 읽은 "이 토큰은 누구의 것인가". 같은 조직 판별과 카드 표시에 쓴다.
struct ClaudeIdentity: Codable, Equatable {
    var accountUUID: String?
    var organizationUUID: String?
    var email: String?
    var organizationName: String?
    /// 예: "claude_pro", "claude_max", "claude_team", "claude_enterprise"
    var organizationType: String?
    /// 예: "default_claude_max_5x"
    var rateLimitTier: String?

    /// 카드에 표시할 한 줄 (예: "me@example.com · TexCorps (Team)")
    var label: String {
        var parts: [String] = []
        if let email, !email.isEmpty { parts.append(email) }
        var org = organizationName ?? ""
        if let kind = PlanDetection.claudePlan(organizationType: organizationType, subscriptionType: nil, rateLimitTier: nil) {
            org = org.isEmpty ? kind : "\(org) (\(kind))"
        }
        if !org.isEmpty { parts.append(org) }
        return parts.joined(separator: " · ")
    }

    /// 같은 계정·같은 조직의 토큰인지 (조직 UUID 기준, 계정 UUID를 알면 그것도 비교).
    func sameOrganization(as other: ClaudeIdentity) -> Bool {
        guard let mine = organizationUUID, let theirs = other.organizationUUID,
              !mine.isEmpty, mine == theirs else { return false }
        if let a = accountUUID, let b = other.accountUUID, !a.isEmpty, !b.isEmpty {
            return a == b
        }
        return true
    }
}

// MARK: - 고정된 로그인(프로필)

/// QuotaBar가 자체 보관하는 Claude Code 로그인 사본. 계정 키체인 항목에
/// `claude-profile:<base64 JSON>` 형태로 저장된다. Claude Code의 현재 로그인과 독립적으로 동작한다.
struct ClaudeProfile: Codable {
    static let credentialPrefix = "claude-profile:"

    var accessToken: String
    var refreshToken: String?
    /// ms epoch (Claude Code 자격증명과 같은 단위)
    var expiresAtMs: Double?
    var subscriptionType: String?
    var rateLimitTier: String?
    var identity: ClaudeIdentity?
    var capturedAtMs: Double
    /// true = 브라우저 로그인으로 만든 QuotaBar 전용 계보. Claude Code·cswap과 토큰을 맞추지 않는다.
    var ownLineage: Bool?

    init(accessToken: String, refreshToken: String?, expiresAt: Date?, subscriptionType: String?,
         rateLimitTier: String?, identity: ClaudeIdentity?, capturedAt: Date, ownLineage: Bool? = nil) {
        self.ownLineage = ownLineage
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAtMs = expiresAt.map { $0.timeIntervalSince1970 * 1000 }
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
        self.identity = identity
        self.capturedAtMs = capturedAt.timeIntervalSince1970 * 1000
    }

    var expiresAt: Date? {
        get { expiresAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } }
        set { expiresAtMs = newValue.map { $0.timeIntervalSince1970 * 1000 } }
    }

    var capturedAt: Date { Date(timeIntervalSince1970: capturedAtMs / 1000) }

    var credentials: ClaudeConnector.Credentials {
        ClaudeConnector.Credentials(accessToken: accessToken, refreshToken: refreshToken,
                                    expiresAt: expiresAt, source: nil,
                                    subscriptionType: subscriptionType, rateLimitTier: rateLimitTier)
    }

    /// 표시용 (예: "me@example.com · TexCorps (Team)"); 식별 정보가 없으면 캡처 시각.
    var displayLabel: String {
        if let identity, !identity.label.isEmpty { return identity.label }
        return "고정된 Claude Code 로그인 (\(capturedAt.formatted(date: .abbreviated, time: .shortened)))"
    }

    /// 키체인에 저장되는 자격증명 문자열. base64라 공백/비ASCII 없이 `security` CLI를 안전하게 통과한다.
    var encodedCredential: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return Self.credentialPrefix + data.base64EncodedString()
    }

    static func isProfile(_ credential: String) -> Bool {
        credential.hasPrefix(credentialPrefix)
    }

    static func decode(_ credential: String) -> ClaudeProfile? {
        guard isProfile(credential) else { return nil }
        let body = String(credential.dropFirst(credentialPrefix.count))
        guard let data = Data(base64Encoded: body) else { return nil }
        return try? JSONDecoder().decode(ClaudeProfile.self, from: data)
    }
}
