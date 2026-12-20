package com.gggateway.app

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.MutableContextWrapper
import android.graphics.Color
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.CookieManagerCompat
import androidx.webkit.Profile
import androidx.webkit.ProfileStore
import androidx.webkit.ServiceWorkerClientCompat
import androidx.webkit.ServiceWorkerControllerCompat
import androidx.webkit.UserAgentMetadata
import androidx.webkit.WebSettingsCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.gggateway.gateway.Account
import com.gggateway.gateway.AccountCookieJar
import com.gggateway.gateway.AccountCookieSource
import com.gggateway.gateway.AccountSigner
import com.gggateway.gateway.AccountTier
import com.gggateway.gateway.ApiProtocol
import com.gggateway.gateway.AuthRequiredFailure
import com.gggateway.gateway.BrowserUserAgent
import com.gggateway.gateway.CaptureCategory
import com.gggateway.gateway.CaptureSummary
import com.gggateway.gateway.CapturedTraffic
import com.gggateway.gateway.CookieImport
import com.gggateway.gateway.CookieSeed
import com.gggateway.gateway.DiagnosticRedaction
import com.gggateway.gateway.GatewayFailure
import com.gggateway.gateway.GatewayState
import com.gggateway.gateway.LogLevel
import com.gggateway.gateway.Playground
import com.gggateway.gateway.RawTrafficStore
import com.gggateway.gateway.RegionPaused
import com.gggateway.gateway.RuntimeLogStore
import com.gggateway.gateway.SessionMaterial
import com.gggateway.gateway.SignedRequest
import com.gggateway.gateway.SignerMode
import com.gggateway.gateway.VerificationRequiredFailure
import com.gggateway.gateway.WaaSessionChallenge
import com.gggateway.gateway.WaaCookieBridge
import com.gggateway.gateway.WaaFailure
import com.gggateway.gateway.WaaInterpreterCache
import com.gggateway.gateway.ScriptDiagnostics
import com.gggateway.gateway.UpstreamDiagnostics
import com.gggateway.gateway.WaaNetworkClient
import com.gggateway.gateway.WaaPendingTermsAcceptance
import com.gggateway.gateway.WaaProtocol
import com.gggateway.gateway.WaaShellBridge
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume

private const val UNREADABLE_ACCOUNT_LOGIN = "当前系统 WebView 无法读取此账号的登录状态，请重新登录或导入 Cookie。"

// Profile and script features are checked before creating a page or accessing its profile.
@SuppressLint("RequiresFeature")
class AndroidSignerPool(
    context: Context,
    private val state: GatewayState,
    private val logs: RuntimeLogStore,
    private val scope: CoroutineScope,
    private val onEditBeginning: (accountId: String) -> Unit,
    private val onRegionPaused: suspend (String) -> Unit,
    private val captures: RawTrafficStore? = null,
) : AccountSigner {
    private val app = context.applicationContext
    private val script by lazy { app.assets.open("playground-hook.js").bufferedReader().use { it.readText() } }
    private val fallbackApiKey by lazy { app.assets.open("playground-site-key.txt").bufferedReader().use { it.readText().trim() } }
    private val waaClient = WaaNetworkClient()
    private val waaCache = WaaInterpreterCache(app.cacheDir.resolve("waa-interpreters"))
    private val pages = LinkedHashMap<String, SignerPage>(8, 0.75f, true)
    private val loginDrafts = ConcurrentHashMap<String, LoginDraft>()
    private val defaultBrowser = Mutex()
    private val displayPages = mutableMapOf<String, DisplayPage>()
    private val editing = ConcurrentHashMap<String, CredentialEdit>()
    private val pendingCookieFlushes = ConcurrentHashMap<CookieManager, Job>()
    private val changedSlots = MutableStateFlow(0L)
    private val statuses = MutableStateFlow<Map<String, String>>(emptyMap())
    val pageStatuses = statuses.asStateFlow()
    private val detectedSupport = MutableStateFlow<WebViewSupport?>(null)
    internal val webViewSupport = detectedSupport.asStateFlow()
    @Volatile var ready = false
        private set
    private var online = false
    private var cachedUserAgent = ""

    init {
        scope.launch(Dispatchers.Main.immediate) {
            state.state.map { it.config.activeWebViews }.distinctUntilChanged().collect { daemonSignal() }
        }
        scope.launch(Dispatchers.Main.immediate) {
            var previous: SignerMode? = null
            state.state.map { it.config.signerMode }.distinctUntilChanged().collect { mode ->
                if (previous != null && previous != mode) {
                    logs.log("Session", "签名模式已切换为：${mode.label}")
                    detachAllSigningPages(GatewayFailure(503, "签名模式已切换，正在重建签名器。"))
                }
                previous = mode
            }
        }
    }

    override fun isEditing(accountId: String): Boolean = editing.containsKey(accountId)

    internal fun detectWebView() {
        val support = runCatching { WebViewSupport.detect(app) }.getOrDefault(WebViewSupport())
        detectedSupport.value = support
        if (support.available) {
            if (WebViewFeature.isFeatureSupported(WebViewFeature.SERVICE_WORKER_BASIC_USAGE)) {
                // Unconditionally intercept default-profile Service Workers so legacy/compat WAA shells never leak
                // network traffic even if a login page is open or after WebView upgrades to multi-profile.
                runCatching {
                    ServiceWorkerControllerCompat.getInstance().setServiceWorkerClient(
                        object : ServiceWorkerClientCompat() {
                            override fun shouldInterceptRequest(request: WebResourceRequest): WebResourceResponse? =
                                interceptCompatibilityShellRequest(request)
                        },
                    )
                }
            }
            val pkg = listOf(support.packageName, support.versionName).filter(String::isNotEmpty).joinToString("/")
                .ifEmpty { "unknown" }
            val chrome = support.chromiumVersion.ifEmpty { "unknown" }
            logs.log(
                "Session",
                "WebView 已检测：$pkg · Chrome/$chrome · profiles=${support.profiles} · messages=${support.messages}",
            )
        }
    }

    fun supportIssue(): String? = detectedSupport.value?.signerIssue

    override fun supportsAccount(account: Account): Boolean {
        val support = detectedSupport.value ?: return false
        return support.available && when (account.cookieSource) {
            AccountCookieSource.PROFILE -> support.profiles
            AccountCookieSource.JAR -> true
            AccountCookieSource.DEFAULT_WEBVIEW -> defaultAccount()?.id == account.id
        }
    }

    internal fun loginIssue(accountId: String?, support: WebViewSupport? = detectedSupport.value): String? {
        if (support == null) return "正在检查系统 WebView。"
        if (!support.available) return "无法使用 Android System WebView，请安装或更新后重新打开应用。"
        return null
    }

    internal fun requiresReloginConfirmation(account: Account): Boolean =
        detectedSupport.value?.profiles == false && account.signedIn && account.cookieSource == AccountCookieSource.DEFAULT_WEBVIEW

    internal fun canDisplay(account: Account): Boolean =
        signerModeFor(account) == SignerMode.FULL_PAGE && supportsAccount(account)

    private fun signerModeFor(account: Account): SignerMode =
        if (detectedSupport.value?.fullPage == true && account.cookieSource == AccountCookieSource.PROFILE) {
            state.snapshot.config.signerMode
        } else SignerMode.WAA_BRIDGE

    private fun defaultAccount() =
        state.snapshot.accounts.firstOrNull { it.cookieSource == AccountCookieSource.DEFAULT_WEBVIEW }

    private fun defaultLoginLimit(account: Account) =
        "无法导出账号「${account.label}」当前的网页登录状态，请先重新登录或删除该账号，或改用「导入 Cookie」。"

    suspend fun start() = onMain {
        if (detectedSupport.value == null) throw GatewayFailure(503, "正在检查系统 WebView。")
        supportIssue()?.let { throw GatewayFailure(503, it) }
        online = true
        daemonSignal()
    }

    suspend fun stop() = onMain {
        online = false
        flushPendingCookiesNow()
        val stopped = GatewayFailure(503, "本地服务已停止。")
        pages.values.toList().forEach { it.destroy(stopped) }
        pages.clear()
        displayPages.values.toList().forEach { it.close() }
        displayPages.clear()
        statuses.value = emptyMap()
        ready = false
        daemonSignal()
    }

    suspend fun pauseForRegion(message: String) = onMain {
        val reason = RegionPaused(message)
        pages.values.toList().forEach { it.destroy(reason) }
        pages.clear()
        statuses.value = emptyMap()
        ready = false
        daemonSignal()
    }

    private fun detachAllSigningPages(reason: Exception) {
        val detached = pages.values.toList()
        pages.clear()
        for (page in detached) {
            if (page.references == 0 && page.displays == 0) {
                page.destroy(reason)
                setStatus(page.account.id, null)
            }
        }
        ready = pages.values.any { it.signed }
        daemonSignal()
    }

    private suspend fun <T> onMain(block: suspend () -> T): T = withContext(Dispatchers.Main.immediate) { block() }

    private fun profileStore(): ProfileStore {
        if (detectedSupport.value?.profiles != true) throw GatewayFailure(503, UNREADABLE_ACCOUNT_LOGIN)
        return ProfileStore.getInstance()
    }

    private fun profile(account: Account): Profile = profileStore().getOrCreateProfile(account.profileName)

    private fun browserCookies(account: Account): CookieManager? = when (account.cookieSource) {
        AccountCookieSource.PROFILE -> profile(account).cookieManager
        AccountCookieSource.DEFAULT_WEBVIEW -> CookieManager.getInstance()
        AccountCookieSource.JAR -> null
    }

    private fun cookiesFor(account: Account, url: String): String =
        if (account.cookieSource == AccountCookieSource.JAR) AccountCookieJar.header(account.storedCookies, url)
        else browserCookies(account)?.getCookie(url).orEmpty()

    suspend fun cleanupProfiles() = onMain {
        if (detectedSupport.value?.available == true && defaultAccount() == null && defaultBrowser.tryLock()) {
            try {
                if (CookieManager.getInstance().hasCookies()) clearUnusedDefaultBrowser()
            } finally { defaultBrowser.unlock() }
        }
        if (detectedSupport.value?.profiles != true) return@onMain
        val directory = profileStore()
        val expected = state.snapshot.accounts.filter { it.cookieSource == AccountCookieSource.PROFILE }
            .mapTo(HashSet()) { it.profileName }
        val abandoned = directory.allProfileNames.filter { it.startsWith("acct_") && it !in expected }.toSet()
        val toRemove = abandoned + state.snapshot.pendingProfileDeletes.filterNot { it in expected }
        val failed = toRemove.filterNot { name ->
            name !in directory.allProfileNames || runCatching { directory.deleteProfile(name) }.getOrDefault(false)
        }.toSet()
        state.update { it.copy(pendingProfileDeletes = failed) }
    }

    override suspend fun material(account: Account): SessionMaterial = material(account, allowOffline = false)

    override suspend fun material(account: Account, allowOffline: Boolean): SessionMaterial = onMain {
        checkUsable(account, requireOnline = !allowOffline)
        val current = state.account(account.id) ?: account
        buildMaterial(current, pages[account.profileName]?.metadata)
    }

    private fun buildMaterial(account: Account, metadata: PageMetadata?): SessionMaterial {
        val agent = cachedUserAgent.ifEmpty {
            BrowserUserAgent.fromWebView(android.webkit.WebSettings.getDefaultUserAgent(app)).also { cachedUserAgent = it }
        }
        return SessionMaterial(
            cookiesFor(account, generationUrl),
            cookiesFor(account, Playground.ORIGIN),
            metadata?.authUser ?: account.authUser,
            agent,
            metadata?.apiKey?.takeIf { it.isNotBlank() } ?: fallbackApiKey,
            metadata?.headers.orEmpty(),
        )
    }

    override suspend fun sign(account: Account, digest: String, reload: Boolean, promptSample: String): SignedRequest = onMain {
        try {
            signOnce(account, digest, reload, promptSample)
        } catch (_: RendererGone) {
            signOnce(account, digest, reload = false, promptSample = promptSample)
        }
    }

    private suspend fun signOnce(account: Account, digest: String, reload: Boolean, promptSample: String): SignedRequest {
        val mode = signerModeFor(account)
        val page = acquire(account, mode)
        return try {
            page.operations.withLock {
                checkUsable(account)
                val result = when (page.mode) {
                    SignerMode.WAA_BRIDGE -> page.withDeadline(45_000, "WAA 签名") {
                        page.signWaa(digest, promptSample, reload)
                    } ?: run {
                        removePage(page, GatewayFailure(502, "WAA 签名超时。"))
                        throw GatewayFailure(502, "WAA 签名超时。")
                    }
                    SignerMode.FULL_PAGE -> page.withDeadline(40_000, "网页签名") {
                        page.sign(digest, reload)
                    } ?: run {
                        removePage(page, GatewayFailure(502, "网页签名超时。"))
                        throw GatewayFailure(502, "网页签名超时。")
                    }
                }
                checkUsable(account)
                page.requireOpen()
                val info = page.metadata
                state.updateAccount(account.id, account.revision) { current ->
                    current.copy(
                        email = info.email.ifBlank { current.email },
                        authUser = info.authUser ?: current.authUser,
                        tier = current.tier.mergingHeaderTier(info.detectedTier),
                    )
                }
                checkUsable(account)
                page.requireOpen()
                setStatus(account.id, if (page.mode == SignerMode.WAA_BRIDGE) "WAA 已就绪" else "已连接")
                ready = true
                SignedRequest(result, buildMaterial(state.account(account.id) ?: account, info))
            }
        } finally {
            release(page)
        }
    }

    override suspend fun acceptCookies(account: Account, url: String, headers: List<String>) =
        acceptCookies(account, url, headers, allowOffline = false)

    override suspend fun acceptCookies(account: Account, url: String, headers: List<String>, allowOffline: Boolean) = onMain {
        val requireOnline = !allowOffline
        if (!canAcceptCookies(account, requireOnline)) return@onMain
        when (account.cookieSource) {
            AccountCookieSource.JAR -> state.updateAccount(account.id, account.revision) { current ->
                if (canAcceptCookies(current, requireOnline)) current.copy(
                    storedCookies = AccountCookieJar.accept(current.storedCookies, url, headers)
                ) else current
            }
            AccountCookieSource.DEFAULT_WEBVIEW -> defaultBrowser.withLock { writeBrowserCookies(account, url, headers, requireOnline) }
            AccountCookieSource.PROFILE -> writeBrowserCookies(account, url, headers, requireOnline)
        }
    }

    private fun canAcceptCookies(account: Account, requireOnline: Boolean = true): Boolean =
        (!requireOnline || online) && state.matches(account) && !isEditing(account.id) && supportsAccount(account)

    private suspend fun writeBrowserCookies(account: Account, url: String, headers: List<String>, requireOnline: Boolean = true) {
        if (!canAcceptCookies(account, requireOnline)) return
        val manager = requireNotNull(browserCookies(account))
        for (header in headers) {
            if (!canAcceptCookies(account, requireOnline)) return
            withTimeoutOrNull(3000) { setCookie(manager, url, header) }
        }
        scheduleCookieFlush(manager)
    }

    private fun scheduleCookieFlush(manager: CookieManager) {
        pendingCookieFlushes.remove(manager)?.cancel()
        val job = scope.launch(Dispatchers.IO) {
            delay(250)
            runCatching { manager.flush() }
        }
        pendingCookieFlushes[manager] = job
        job.invokeOnCompletion { pendingCookieFlushes.remove(manager, job) }
    }

    private fun flushPendingCookiesNow() {
        val managers = pendingCookieFlushes.keys.toList()
        for (manager in managers) {
            pendingCookieFlushes.remove(manager)?.cancel()
            runCatching { manager.flush() }
        }
    }

    suspend fun refreshPage(account: Account) = onMain {
        checkUsable(account)
        val mode = signerModeFor(account)
        val page = acquire(account, mode)
        try {
            page.operations.withLock {
                checkUsable(account)
                val metadata = when (page.mode) {
                    SignerMode.WAA_BRIDGE -> page.withDeadline(40_000, "WAA 桥接初始化") { page.prepareWaaBridge(reload = true) }
                        ?: run {
                            val error = GatewayFailure(502, "WAA 桥接初始化超时。")
                            removePage(page, error)
                            throw error
                        }
                    SignerMode.FULL_PAGE -> page.withDeadline(33_000, "网页连接") { page.bootstrap(reload = true) }
                        ?: run {
                            val error = GatewayFailure(502, "网页连接超时。")
                            removePage(page, error)
                            throw error
                        }
                }
                if (page.alive) {
                    state.updateAccount(account.id, account.revision) {
                        it.copy(
                            email = metadata.email.ifBlank { it.email },
                            authUser = metadata.authUser ?: it.authUser,
                            tier = it.tier.mergingHeaderTier(metadata.detectedTier),
                        )
                    }
                    setStatus(account.id, if (page.mode == SignerMode.WAA_BRIDGE) "WAA 已就绪" else "已连接")
                    ready = true
                }
            }
        } finally { release(page) }
    }

    suspend fun openPage(id: String, account: Account, isCurrent: () -> Boolean): DisplayPage = onMain {
        requireBrowserRoute(isCurrent)
        checkDisplayUsable(account)
        liveDisplay(id)?.let { return@onMain it }
        if (state.snapshot.regionPause != null) {
            val standalone = SignerPage(account, mode = SignerMode.FULL_PAGE, standaloneDisplay = true)
            try {
                requireBrowserRoute(isCurrent)
                checkDisplayUsable(account)
                standalone.load()
                return@onMain DisplayPage(standalone, accountId = account.id) {
                    runCatching {
                        if (state.matches(account) && !isEditing(account.id)) {
                            browserCookies(account)?.flush()
                        }
                    }
                    standalone.destroy(GatewayFailure(503, "账号网页已关闭。"))
                }.also { displayPages[id] = it }
            } catch (error: Exception) {
                standalone.destroy(error)
                throw error
            }
        }
        val page = acquire(account, SignerMode.FULL_PAGE)
        try {
            requireBrowserRoute(isCurrent)
            checkDisplayUsable(account)
            page.requireOpen()
            liveDisplay(id)?.let {
                release(page)
                return@onMain it
            }
            if (!page.requested) page.load()
            page.displays++
            DisplayPage(page, accountId = account.id) { page.displays--; release(page) }.also { displayPages[id] = it }
        } catch (error: Exception) {
            release(page)
            throw error
        }
    }

    suspend fun reloadDisplayPage(id: String, account: Account, isCurrent: () -> Boolean): DisplayPage = onMain {
        requireBrowserRoute(isCurrent)
        checkDisplayUsable(account)
        val display = liveDisplay(id) ?: return@onMain openPage(id, account, isCurrent)
        display.page.operations.withLock {
            requireBrowserRoute(isCurrent)
            checkDisplayUsable(account)
            if (displayPages[id] !== display) throw GatewayFailure(503, "账号网页已关闭。")
            display.page.load()
        }
        display
    }

    private fun liveDisplay(id: String): DisplayPage? {
        val display = displayPages[id] ?: return null
        if (display.page.alive) return display
        displayPages.remove(id)
        display.close()
        return null
    }

    suspend fun closePage(id: String) = onMain { displayPages.remove(id)?.close() }

    class DisplayPage internal constructor(
        internal val page: SignerPage,
        internal val accountId: String,
        private val dispose: () -> Unit,
    ) {
        private var closed = false
        fun close() {
            if (closed) return
            closed = true
            dispose()
        }
    }

    internal class CredentialEdit(val accountId: String)

    class LoginDraft internal constructor(
        val id: String,
        val original: Account?,
        val staged: Account,
        internal val page: SignerPage,
        internal val edit: CredentialEdit?,
        internal val browserLease: Any?,
    ) {
        internal var activeExport: Job? = null
    }

    private suspend fun requireBrowserRoute(isCurrent: () -> Boolean) {
        currentCoroutineContext().ensureActive()
        if (!isCurrent()) throw CancellationException("账号网页已关闭。")
    }

    suspend fun beginLogin(
        id: String, previous: Account?, label: String, activity: Activity, confirmedResetRevision: String?, isCurrent: () -> Boolean,
    ): LoginDraft = onMain {
        requireBrowserRoute(isCurrent)
        loginIssue(previous?.id)?.let { throw GatewayFailure(503, it) }
        loginDrafts[id]?.let { return@onMain it }
        if (previous != null && requiresReloginConfirmation(previous) && previous.revision != confirmedResetRevision) {
            throw GatewayFailure(409, "重新登录会先清除当前登录状态，请返回确认后再试。")
        }
        val edit = previous?.let(::beginEdit)
        var lease: Any? = null
        var staged: Account? = null
        var browser: SignerPage? = null
        try {
            val original = if (detectedSupport.value?.profiles == true) previous else {
                val token = Any()
                if (!defaultBrowser.tryLock(token)) throw GatewayFailure(409, "另一个网页登录正在进行，请稍后重试。")
                lease = token
                prepareDefaultLogin(previous)
            }
            requireBrowserRoute(isCurrent)
            val source = if (lease == null) AccountCookieSource.PROFILE else AccountCookieSource.DEFAULT_WEBVIEW
            val candidate = stage(original, label, original?.authUser ?: 0, source)
            staged = candidate
            val page = SignerPage(candidate, mode = SignerMode.FULL_PAGE, loginActivity = activity)
            browser = page
            page.load()
            LoginDraft(id, original, candidate, page, edit, lease).also { loginDrafts[id] = it }
        } catch (error: Exception) {
            withContext(NonCancellable) {
                try {
                    browser?.destroy(error)
                    staged?.takeIf { it.cookieSource == AccountCookieSource.PROFILE }?.let { retireProfile(it.profileName) }
                } finally {
                    try {
                        lease?.let { releaseDefaultBrowser(it) }
                    } finally { edit?.let(::endEdit) }
                }
            }
            throw error
        }
    }

    private suspend fun prepareDefaultLogin(previous: Account?): Account? {
        val owner = defaultAccount()
        var original = previous
        if (owner != null) {
            val editingOther = if (owner.id == previous?.id) null else beginEdit(owner)
            try {
                val saved = if (owner.signedIn) exportDefaultCookies(owner) else emptyList()
                if (saved == null && owner.id != previous?.id) {
                    throw GatewayFailure(409, defaultLoginLimit(owner))
                }
                state.updateAccount(owner.id, owner.revision) { current ->
                    if (saved != null) current.copy(
                        cookieSource = AccountCookieSource.JAR,
                        storedCookies = saved,
                        profileId = UUID.randomUUID().toString(),
                        revision = UUID.randomUUID().toString(),
                    ) else current.replaceLogin(signedIn = false).copy(profileId = UUID.randomUUID().toString())
                }
                if (owner.id == previous?.id) original = requireNotNull(state.account(owner.id))
            } finally { editingOther?.let(::endEdit) }
        }
        clearBrowserData(CookieManager.getInstance(), WebStorage.getInstance())
        return original
    }

    private suspend fun exportDefaultCookies(
        account: Account,
        shouldContinue: () -> Boolean = { true },
    ): List<CookieSeed>? {
        val manager = CookieManager.getInstance()
        val supportCookieInfo = detectedSupport.value?.cookieInfo == true
        val urls = defaultExportUrls(account)
        return withContext(Dispatchers.IO) {
            exportDefaultCookiesOnIo(manager, supportCookieInfo, account, urls, shouldContinue)
        }
    }

    private suspend fun exportDefaultCookiesForDraft(draft: LoginDraft, account: Account): List<CookieSeed>? {
        draft.activeExport?.let { existing ->
            if (existing.isActive) throw GatewayFailure(409, "正在保存账号登录状态，请稍候。")
            existing.join()
            if (draft.activeExport === existing) draft.activeExport = null
            if (!draft.page.alive || loginDrafts[draft.id] !== draft) throw GatewayFailure(503, "登录页面已关闭。")
        }
        val manager = CookieManager.getInstance()
        val supportCookieInfo = detectedSupport.value?.cookieInfo == true
        val urls = defaultExportUrls(account)
        val deferred = scope.async(Dispatchers.IO) {
            exportDefaultCookiesOnIo(manager, supportCookieInfo, account, urls) {
                draft.page.alive && loginDrafts[draft.id] === draft
            }
        }
        draft.activeExport = deferred
        return try {
            deferred.await()
        } catch (error: CancellationException) {
            deferred.cancel()
            currentCoroutineContext().ensureActive()
            throw GatewayFailure(503, "登录页面已关闭。")
        } finally {
            if (draft.activeExport === deferred && deferred.isCompleted) draft.activeExport = null
        }
    }

    private fun defaultExportUrls(account: Account): List<String> = listOf(
        generationUrl, Playground.ORIGIN, Playground.chatUrl(account.authUser),
        "${Playground.RPC}/ListModels", "${Playground.RPC}/GetAiStudioBenefitTier",
        WaaProtocol.LOGGING_CONTEXT_URL, WaaProtocol.ACCEPT_TERMS_URL, WaaProtocol.CREATE_URL,
        "https://accounts.google.com/",
    )

    private suspend fun exportDefaultCookiesOnIo(
        manager: CookieManager,
        supportCookieInfo: Boolean,
        account: Account,
        urls: List<String>,
        shouldContinue: () -> Boolean,
    ): List<CookieSeed>? {
        val job = currentCoroutineContext()[Job]
        fun checkActive() {
            job?.ensureActive()
            if (!shouldContinue()) throw CancellationException("登录页面已关闭。")
        }
        if (supportCookieInfo) {
            val fullExport = try {
                val records = urls.fold(emptyList<CookieSeed>()) { cookies, url ->
                    checkActive()
                    AccountCookieJar.restore(cookies, url, CookieManagerCompat.getCookieInfo(manager, url))
                }
                validatedExport(account, manager, urls, records, ::checkActive)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                null
            }
            if (fullExport != null) return fullExport
        }
        return try {
            val records = AccountCookieJar.fromBrowserCookieLookup(urls) { url ->
                checkActive()
                manager.getCookie(url).orEmpty()
            }
            validatedExport(account, manager, urls, records, ::checkActive)
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            null
        }
    }

    private fun validatedExport(
        account: Account,
        manager: CookieManager,
        urls: List<String>,
        records: List<CookieSeed>,
        checkActive: () -> Unit,
    ): List<CookieSeed>? {
        val hasLogin = SessionMaterial(
            upstreamCookies = AccountCookieJar.header(records, generationUrl),
            studioCookies = AccountCookieJar.header(records, Playground.ORIGIN),
            authUser = account.authUser,
            userAgent = "",
            apiKey = "",
        ).hasLogin
        return records.takeIf {
            hasLogin && urls.all { url ->
                checkActive()
                AccountCookieJar.matchesBrowserAuthentication(records, url, manager.getCookie(url).orEmpty())
            }
        }
    }

    suspend fun finishLogin(draft: LoginDraft): String = onMain {
        val page = draft.page
        if (!page.alive || loginDrafts[draft.id] !== draft) throw GatewayFailure(503, "登录页面已关闭。")
        val session = buildMaterial(draft.staged, null)
        if (!session.hasLogin) throw GatewayFailure(401, "请先在网页完成 Google 账号登录。")
        val meta = withTimeoutOrNull(2500) { page.inspect() } ?: PageMetadata()
        var account = draft.staged.copy(signedIn = true, email = meta.email, authUser = meta.authUser ?: draft.staged.authUser)
        if (!page.alive || loginDrafts[draft.id] !== draft) throw GatewayFailure(503, "登录页面已关闭。")
        browserCookies(draft.staged)?.flush()
        if (draft.browserLease != null) {
            exportDefaultCookiesForDraft(draft, account)?.let {
                account = account.copy(cookieSource = AccountCookieSource.JAR, storedCookies = it)
            }
            if (!page.alive || loginDrafts[draft.id] !== draft) throw GatewayFailure(503, "登录页面已关闭。")
        }
        loginDrafts.remove(draft.id)
        withContext(NonCancellable) {
            try {
                commit(draft.original, account, draft.browserLease)
            } catch (error: Exception) {
                if (page.alive) loginDrafts[draft.id] = draft
                else closeLogin(draft, error)
                throw error
            }
            closeLogin(draft, GatewayFailure(502, "登录页面已关闭。"))
        }
        account.id
    }

    internal fun loginPage(id: String): SignerPage? = loginDrafts[id]?.page?.takeIf { it.alive }

    suspend fun cancelLogin(id: String) = onMain {
        val draft = loginDrafts.remove(id) ?: return@onMain
        draft.activeExport?.cancel()
        closeLogin(draft, GatewayFailure(502, "登录页面已关闭。"))
    }

    private suspend fun closeLogin(draft: LoginDraft, reason: Exception) = withContext(NonCancellable) {
        try {
            try {
                draft.page.destroy(reason)
            } finally {
                draft.activeExport?.let { exportJob ->
                    exportJob.cancelAndJoin()
                    if (draft.activeExport === exportJob) draft.activeExport = null
                }
            }
            if (draft.staged.cookieSource == AccountCookieSource.PROFILE &&
                state.account(draft.staged.id)?.profileId != draft.staged.profileId) retireProfile(draft.staged.profileName)
        } finally {
            try {
                draft.browserLease?.let { releaseDefaultBrowser(it) }
            } finally { draft.edit?.let(::endEdit) }
        }
    }

    private suspend fun releaseDefaultBrowser(lease: Any) {
        try {
            clearUnusedDefaultBrowser()
        } finally { defaultBrowser.unlock(lease) }
    }

    private suspend fun clearUnusedDefaultBrowser() {
        if (defaultAccount()?.signedIn == true) return
        try {
            clearBrowserData(CookieManager.getInstance(), WebStorage.getInstance())
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            logs.log("Session", "清理临时网页登录数据失败。", LogLevel.WARN)
        }
    }

    suspend fun importCookies(previous: Account?, label: String, input: String, authUser: Int): String {
        val cookies = withContext(Dispatchers.Default) { CookieImport.parse(input) }
        return onMain {
            val source = if (detectedSupport.value?.profiles == true) AccountCookieSource.PROFILE else AccountCookieSource.JAR
            val staged = stage(previous, label, authUser, source).let {
                if (source == AccountCookieSource.JAR) it.copy(storedCookies = cookies) else it
            }
            val edit = previous?.let(::beginEdit)
            try {
                browserCookies(staged)?.let { manager ->
                    manager.setAcceptCookie(true)
                    val written = withTimeoutOrNull(25_000) {
                        for (cookie in cookies) setCookie(manager, cookie.url, cookie.setCookieHeader())
                        true
                    } ?: false
                    manager.flush()
                    if (!written) throw GatewayFailure(400, "导入 Cookie 超时，请重试。")
                }
                if (!buildMaterial(staged, null).hasLogin) throw GatewayFailure(400, "未能导入有效的 Google 登录 Cookie。")
                commit(previous, staged.copy(signedIn = true))
                staged.id
            } catch (error: Exception) {
                if (source == AccountCookieSource.PROFILE && state.account(staged.id)?.profileId != staged.profileId) {
                    retireProfile(staged.profileName)
                }
                throw error
            } finally {
                edit?.let(::endEdit)
            }
        }
    }

    suspend fun logout(account: Account) = onMain {
        val edit = beginEdit(account)
        try {
            commit(account, stage(account, account.label, account.authUser))
        } finally { endEdit(edit) }
    }

    suspend fun delete(account: Account) = onMain {
        val edit = beginEdit(account)
        try {
            withContext(NonCancellable) {
                state.update { current -> current.copy(accounts = current.accounts.filterNot { it.id == account.id },
                    pendingProfileDeletes = current.pendingProfileDeletes + pendingProfile(account)) }
                retireCredentials(account)
                setStatus(account.id, null)
            }
        } finally { endEdit(edit) }
    }

    private fun stage(
        previous: Account?, label: String, authUser: Int,
        source: AccountCookieSource = if (detectedSupport.value?.profiles == true) AccountCookieSource.PROFILE else AccountCookieSource.JAR,
    ): Account {
        if (previous == null) {
            val safeLabel = if (DiagnosticRedaction.looksLikeCookie(label)) {
                "账号 ${state.snapshot.accounts.size + 1}"
            } else {
                DiagnosticRedaction.sanitizeAccountLabel(label).ifEmpty { "账号 ${state.snapshot.accounts.size + 1}" }
            }
            return Account(label = safeLabel, authUser = authUser, cookieSource = source)
        }
        return previous.replaceLogin(false, authUser = authUser)
            .copy(profileId = UUID.randomUUID().toString(), cookieSource = source)
    }

    private fun beginEdit(account: Account): CredentialEdit {
        val edit = CredentialEdit(account.id)
        if (!state.matches(account) || editing.putIfAbsent(account.id, edit) != null) {
            throw GatewayFailure(409, "账号正在编辑或已变更。")
        }
        try {
            onEditBeginning(account.id)
            pages[account.profileName]?.let { removePage(it, GatewayFailure(401, "账号登录状态已变更。")) }
            displayPages.entries.filter { it.value.accountId == account.id }.map { it.key }.forEach { key ->
                displayPages.remove(key)?.close()
            }
            daemonSignal()
            return edit
        } catch (error: Exception) {
            endEdit(edit)
            throw error
        }
    }

    private fun endEdit(edit: CredentialEdit) {
        if (editing.remove(edit.accountId, edit)) daemonSignal()
    }

    private suspend fun commit(previous: Account?, account: Account, browserLease: Any? = null) = withContext(NonCancellable) {
        state.update { current ->
            if (previous != null && current.accounts.none { it.id == previous.id && it.revision == previous.revision }) {
                throw GatewayFailure(409, "账号已变更，请重新操作。")
            }
            val accounts = if (previous == null) current.accounts + account else current.accounts.map {
                if (it.id == previous.id) it.replaceLogin(account.signedIn, account.email, account.authUser).copy(
                    profileId = account.profileId, cookieSource = account.cookieSource, storedCookies = account.storedCookies,
                ) else it
            }
            current.copy(accounts = accounts,
                pendingProfileDeletes = current.pendingProfileDeletes + pendingProfile(previous))
        }
        if (previous != null && (previous.cookieSource != AccountCookieSource.DEFAULT_WEBVIEW || browserLease == null)) {
            retireCredentials(previous)
        }
        setStatus(account.id, null)
        daemonSignal()
    }

    private fun pendingProfile(account: Account?): List<String> =
        if (account?.cookieSource == AccountCookieSource.PROFILE) listOf(account.profileName) else emptyList()

    private suspend fun retireCredentials(account: Account) {
        when (account.cookieSource) {
            AccountCookieSource.PROFILE -> retireProfile(account.profileName)
            AccountCookieSource.DEFAULT_WEBVIEW -> defaultBrowser.withLock { clearUnusedDefaultBrowser() }
            AccountCookieSource.JAR -> Unit
        }
    }

    private suspend fun retireProfile(name: String) = withContext(NonCancellable) {
        runCatching { discardProfile(name) }.onFailure {
            logs.log("Session", "旧账号网页数据将在下次启动时清理。", LogLevel.WARN)
        }
        Unit
    }

    private suspend fun discardProfile(name: String) {
        if (detectedSupport.value?.profiles != true) return
        val directory = profileStore()
        // A profile loaded in this process can only be physically deleted on a later launch.
        val deleted = name !in directory.allProfileNames || runCatching { directory.deleteProfile(name) }.getOrDefault(false)
        if (!deleted) {
            directory.getProfile(name)?.let { existing ->
                try { clearBrowserData(existing.cookieManager, existing.webStorage) }
                catch (error: GatewayFailure) { logs.log("Session", error.message.orEmpty(), LogLevel.WARN) }
            }
        }
        state.update { it.copy(pendingProfileDeletes = if (deleted) it.pendingProfileDeletes - name else it.pendingProfileDeletes + name) }
    }

    private suspend fun clearBrowserData(cookies: CookieManager, storage: WebStorage) {
        val cleared = withTimeoutOrNull(5000) {
            suspendCancellableCoroutine<Boolean> { continuation ->
                cookies.removeAllCookies { if (continuation.isActive) continuation.resume(true) }
            }
        }
        if (cleared != true) throw GatewayFailure(502, "清除网页登录状态超时。")
        storage.deleteAllData()
        cookies.flush()
    }

    private suspend fun setCookie(manager: CookieManager, url: String, header: String): Boolean = suspendCancellableCoroutine { continuation ->
        manager.setCookie(url, header) { accepted -> if (continuation.isActive) continuation.resume(accepted) }
    }

    private fun checkDisplayUsable(account: Account) {
        if (!online) throw GatewayFailure(503, "本地服务已停止。")
        if (!canDisplay(account)) throw GatewayFailure(503, "当前签名模式不支持查看网页。")
        if (!state.matches(account) || isEditing(account.id)) throw GatewayFailure(401, "账号登录状态已变更。")
    }

    private fun checkUsable(account: Account, requireOnline: Boolean = true) {
        if (requireOnline && !online) throw GatewayFailure(503, "本地服务已停止。")
        state.snapshot.regionPause?.let { throw RegionPaused(it) }
        if (!supportsAccount(account)) throw GatewayFailure(503, UNREADABLE_ACCOUNT_LOGIN)
        if (!state.matches(account) || isEditing(account.id)) throw GatewayFailure(401, "账号登录状态已变更。")
    }

    private suspend fun acquire(account: Account, mode: SignerMode): SignerPage {
        var reserved: SignerPage? = null
        fun reserve(page: SignerPage): SignerPage {
            page.references++
            reserved = page
            return page
        }
        try {
            val result = withTimeoutOrNull(30_000) {
                while (true) {
                    checkUsable(account)
                    val page = pages[account.profileName]
                    if (page != null && page.alive && page.mode == mode) return@withTimeoutOrNull reserve(page)
                    if (page != null && page.mode != mode && page.references == 0 && page.displays == 0) {
                        removePage(page, GatewayFailure(503, "签名模式已切换。"))
                    }
                    val limit = if (mode == SignerMode.WAA_BRIDGE) WAA_BRIDGE_MAX_ACTIVE_WEBVIEWS else state.snapshot.config.activeWebViews
                    while (pages.size >= limit) {
                        val unused = pages.values.firstOrNull { it.references == 0 } ?: break
                        removePage(unused, GatewayFailure(502, "账号网页已关闭。"))
                    }
                    if (pages.size < limit) {
                        val created = SignerPage(account, mode = mode)
                        pages[account.profileName] = created
                        return@withTimeoutOrNull reserve(created)
                    }
                    val mark = changedSlots.value
                    changedSlots.first { it != mark }
                }
                @Suppress("UNREACHABLE_CODE")
                null
            } ?: throw GatewayFailure(503, "账号网页正忙，请稍后重试。")
            reserved = null
            return result
        } finally {
            // A timeout may occur as a reserved page is being returned to the caller.
            reserved?.let(::release)
        }
    }

    private fun release(page: SignerPage) {
        page.references = (page.references - 1).coerceAtLeast(0)
        if (pages[page.account.profileName] !== page && page.references == 0 && page.displays == 0 && page.alive) {
            page.destroy(GatewayFailure(503, "签名器已释放。"))
            if (pages[page.account.profileName] == null) {
                setStatus(page.account.id, null)
            }
            ready = pages.values.any { it.signed }
            daemonSignal()
            return
        }
        page.measureDetached()
        daemonSignal()
    }

    private fun removePage(page: SignerPage, error: Exception) {
        if (pages[page.account.profileName] === page) pages.remove(page.account.profileName)
        page.destroy(error)
        setStatus(page.account.id, null)
        ready = pages.values.any { it.signed }
        daemonSignal()
    }

    private fun daemonSignal() { changedSlots.update { it + 1 } }
    private fun setStatus(id: String, message: String?) = statuses.update { if (message != null) it + (id to message) else it - id }

    internal data class PageMetadata(
        val authUser: Int? = null,
        val email: String = "",
        val apiKey: String = "",
        val headers: Map<String, String> = emptyMap(),
        val detectedTier: AccountTier = AccountTier.UNKNOWN,
    )
    private class PageChanged(val from: Long) : Exception("网页已跳转")
    private class ScriptCallFailure(message: String) : GatewayFailure(502, message)
    private class RendererGone : GatewayFailure(502, "账号网页的渲染进程已退出。")
    private data class Navigation(
        val id: Long = 0,
        val started: String? = null,
        val hasStarted: Boolean = false,
        val committed: String? = null,
        val ready: String? = null,
        val failed: Boolean = false,
    )

    internal inner class SignerPage(
        val account: Account,
        val mode: SignerMode = SignerMode.FULL_PAGE,
        loginActivity: Activity? = null,
        private val standaloneDisplay: Boolean = false,
    ) {
        private val viewContext = MutableContextWrapper(loginActivity ?: app)
        private val view = WebView(viewContext)
        private val login = loginActivity != null
        private val waaShell = !login && !standaloneDisplay && mode == SignerMode.WAA_BRIDGE
        private val compatibilityShell = waaShell && account.cookieSource != AccountCookieSource.PROFILE
        private val pageHook = !waaShell && detectedSupport.value?.let { it.documentStart && it.messages } == true
        val operations = Mutex()
        val loading = MutableStateFlow(true)
        val failure = MutableStateFlow<String?>(null)
        private val open = MutableStateFlow(true)
        val isOpen: StateFlow<Boolean> = open.asStateFlow()
        private val detectedLogin = MutableStateFlow(false)
        val hasLogin: StateFlow<Boolean> = detectedLogin.asStateFlow()
        private val signerReady = MutableStateFlow(false)
        val isSignerReady: StateFlow<Boolean> = signerReady.asStateFlow()
        var references = 0
        var displays = 0
        val alive: Boolean get() = open.value
        private var closedWith: Exception? = null
        val signed: Boolean get() = signerReady.value
        var requested = false
            private set
        var metadata = PageMetadata()
            private set
        private var waaShellLoaded = false
        private var waaVisitId = ""
        private var waaScriptDigest: String? = null
        private var waaExpiresAt = 0L
        private val navigation = MutableStateFlow(Navigation())
        private val waiting = mutableMapOf<String, CompletableDeferred<JSONObject>>()

        init {
            try {
                if (!login && !standaloneDisplay) {
                    supportIssue()?.let { throw GatewayFailure(503, it) }
                    if (!waaShell && !pageHook) throw GatewayFailure(503, "当前 WebView 不支持完整网页签名。")
                }
                if (account.cookieSource == AccountCookieSource.PROFILE) {
                    profileStore()
                    WebViewCompat.setProfile(view, account.profileName)
                }
                val browserAgent = BrowserUserAgent.fromWebView(view.settings.userAgentString)
                view.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = !compatibilityShell
                    if (compatibilityShell) cacheMode = WebSettings.LOAD_NO_CACHE
                    allowFileAccess = false
                    allowContentAccess = false
                    setSupportMultipleWindows(false)
                    javaScriptCanOpenWindowsAutomatically = false
                    userAgentString = browserAgent
                    alignWebViewClientIdentity(this, browserAgent)
                    if (login) {
                        useWideViewPort = true
                        setSupportZoom(true)
                        builtInZoomControls = true
                        displayZoomControls = false
                    }
                }
                cachedUserAgent = browserAgent
                if (!compatibilityShell) browserCookies(account)?.apply {
                    setAcceptCookie(true)
                    setAcceptThirdPartyCookies(view, true)
                }
                view.setBackgroundColor(Color.WHITE)
                view.setRendererPriorityPolicy(WebView.RENDERER_PRIORITY_IMPORTANT, false)
                val origins = setOf(Playground.ORIGIN)
                if (waaShell || pageHook) {
                    WebViewCompat.addWebMessageListener(view, "androidPG", origins) { _, message, origin, mainFrame, _ ->
                        if (!mainFrame || !studio(origin)) return@addWebMessageListener
                        val raw = message.data?.takeIf { it.length <= 1024 * 1024 } ?: return@addWebMessageListener
                        val data = runCatching { JSONObject(raw) }.getOrNull() ?: return@addWebMessageListener
                        val callback = waiting.remove(data.optString("requestId")) ?: return@addWebMessageListener
                        val result = data.optJSONObject("result")
                        if (result != null) callback.complete(result)
                        else callback.completeExceptionally(ScriptCallFailure(ScriptDiagnostics.describe(
                            data.optString("error"), data.optString("name"), data.optInt("line"), data.optInt("column"),
                        )))
                    }
                }
                if (pageHook) {
                    WebViewCompat.addDocumentStartJavaScript(view, script, origins)
                }
                view.webViewClient = PageClient()
                if (!login && !standaloneDisplay) measureDetached()
            } catch (error: Exception) {
                view.destroy()
                throw error
            }
        }

        fun measureDetached() {
            if (!alive || view.parent != null) return
            view.measure(View.MeasureSpec.makeMeasureSpec(1280, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(800, View.MeasureSpec.EXACTLY))
            view.layout(0, 0, 1280, 800)
        }

        fun attach(host: ViewGroup) {
            if (!alive || view.parent === host) return
            (view.parent as? ViewGroup)?.removeView(view)
            viewContext.baseContext = host.context.activityContext() ?: host.context
            host.addView(view, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        }

        fun detach(host: ViewGroup) {
            if (view.parent !== host) return
            host.removeView(view)
            viewContext.baseContext = app
            if (!login && !standaloneDisplay) measureDetached()
        }

        fun goBack(): Boolean {
            if (!alive || !view.canGoBack()) return false
            view.goBack()
            return true
        }

        fun adjustZoom(increase: Boolean) {
            if (!alive || !login) return
            if (increase) view.zoomIn() else view.zoomOut()
        }

        fun updateLoginStatus() {
            if (alive && login) {
                detectedLogin.value = runCatching { buildMaterial(account, null).hasLogin }.getOrDefault(false)
            }
        }

        fun load() {
            requireOpen()
            requested = true
            val index = state.account(account.id)?.takeIf { it.profileId == account.profileId }?.authUser ?: account.authUser
            val url = Playground.chatUrl(index)
            beginNavigation(url)
            if (waaShell) {
                waaShellLoaded = false
                waaScriptDigest = null
                waaExpiresAt = 0L
                val html = if (compatibilityShell) WaaShellBridge.COMPATIBILITY_SHELL_HTML else WaaShellBridge.SHELL_HTML
                view.loadDataWithBaseURL(url, html, "text/html", "utf-8", url)
            } else {
                view.loadUrl(url)
            }
        }

        private var activeDiagnostics: UpstreamDiagnostics? = null

        private fun appState(): String = when ((app as? BridgeApplication)?.startedActivities) {
            null -> "unknown"
            0 -> "background"
            else -> "active"
        }

        private fun elapsed(start: Long) = (System.nanoTime() - start) / 1_000_000L

        private fun appTransition(initial: String): String {
            val current = appState()
            return if (initial == current) initial else "$initial→$current"
        }

        // All operations on a page are serialized by operations.withLock.
        suspend fun <T : Any> withDeadline(timeoutMs: Long, name: String, work: suspend () -> T): T? {
            val diagnostics = currentCoroutineContext()[UpstreamDiagnostics] ?: UpstreamDiagnostics(logs, account.id)
            val initial = appState()
            val started = System.nanoTime()
            activeDiagnostics = diagnostics
            diagnostics.step(name)
            try {
                return withContext(diagnostics) {
                    withTimeoutOrNull(timeoutMs) { work() } ?: run {
                        diagnostics.timeout("$name 总等待超时", elapsed(started), appTransition(initial))
                        null
                    }
                }
            } finally {
                activeDiagnostics = null
            }
        }

        suspend fun signWaa(digest: String, promptSample: String, reload: Boolean): String {
            val expired = waaExpiresAt <= System.currentTimeMillis()
            if (reload) {
                prepareWaaBridge(reload = true)
            }
            return try {
                if (!reload && (!signed || expired)) {
                    prepareWaaBridge(reload = false)
                }
                snapshotWaa(digest, promptSample)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                if (error is RegionPaused || error is VerificationRequiredFailure || error is AuthRequiredFailure || error is RendererGone) {
                    throw error
                }
                checkUsable(account)
                logs.log("Session", "[${account.label}] WAA 签名异常，重建空壳后重试：${error.message}", LogLevel.WARN)
                prepareWaaBridge(reload = true)
                snapshotWaa(digest, promptSample)
            }
        }

        suspend fun prepareWaaBridge(reload: Boolean): PageMetadata {
            checkUsable(account)
            val currentAccount = state.account(account.id) ?: account
            if (!buildMaterial(currentAccount, metadata).hasLogin) {
                throw AuthRequiredFailure("当前账号尚未登录 Google AI Studio，请先网页登录或导入 Cookie。")
            }
            setStatus(account.id, "正在初始化 WAA")

            var refreshMaterial: Pair<String, String>? = null
            val currentDigest = waaScriptDigest
            if (!reload && waaShellLoaded && signed && currentDigest != null) {
                val started = System.nanoTime()
                val initial = appState()
                val prev = try {
                    withTimeoutOrNull(15_000) { snapshotWaa(digest = "", promptSample = "", allowUnbound = true) }
                        .also { if (it == null) activeDiagnostics?.timeout("WAA 续签快照等待超时", elapsed(started), appTransition(initial)) }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    activeDiagnostics?.warn("WAA 续签快照失败，回退全量拉取 Challenge（" + error.javaClass.simpleName + "）")
                    null
                }
                if (!prev.isNullOrEmpty()) {
                    refreshMaterial = currentDigest to prev
                }
            }

            if (reload || !waaShellLoaded || navigation.value.failed) {
                activeDiagnostics?.step("加载 WAA 空壳")
                load()
                val document = withTimeoutOrNull(12_000) { navigation.first { it.ready != null || !alive } }
                    ?: throw GatewayFailure(502, "WAA 空壳加载超时。")
                requireOpen()
                failure.value?.let { throw GatewayFailure(502, it) }
                if (document.ready.isNullOrEmpty()) throw GatewayFailure(502, "WAA 空壳加载失败。")
                waaShellLoaded = true
            }

            val cookieBridge = object : WaaCookieBridge {
                override suspend fun cookiesFor(url: String): String = onMain {
                    checkUsable(account)
                    this@AndroidSignerPool.cookiesFor(state.account(account.id) ?: account, url)
                }

                override suspend fun acceptSetCookies(url: String, headers: List<String>) {
                    acceptCookies(account, url, headers)
                }
            }

            val userAgent = cachedUserAgent.ifBlank {
                BrowserUserAgent.fromWebView(android.webkit.WebSettings.getDefaultUserAgent(app)).also { cachedUserAgent = it }
            }
            var currentAuthUser = metadata.authUser ?: currentAccount.authUser
            val needsMetadata = reload || metadata.apiKey.isBlank() ||
                "x-goog-ext-519733851-bin" !in metadata.headers || "x-aistudio-visit-id" !in metadata.headers

            var pendingTerms: WaaPendingTermsAcceptance? = null
            var pendingTermsApiKey = metadata.apiKey.ifBlank { fallbackApiKey }
            var pendingHeadersToCommit: Map<String, String>? = null

            if (needsMetadata) {
                if (reload || waaVisitId.isEmpty()) {
                    waaVisitId = WaaProtocol.makeVisitToken()
                }
                try {
                    val pageMeta = waaClient.fetchPageMetadata(currentAuthUser, userAgent, cookieBridge)
                    checkUsable(account)
                    val resolvedAuthUser = pageMeta.authUser ?: currentAuthUser
                    currentAuthUser = resolvedAuthUser
                    metadata = metadata.copy(
                        authUser = pageMeta.authUser ?: metadata.authUser,
                        email = pageMeta.email.ifBlank { metadata.email },
                        apiKey = pageMeta.apiKey.ifBlank { metadata.apiKey },
                    )
                    if (pageMeta.email.isNotBlank() || pageMeta.authUser != null) {
                        state.updateAccount(account.id, account.revision) { current ->
                            current.copy(
                                email = pageMeta.email.ifBlank { current.email },
                                authUser = pageMeta.authUser ?: current.authUser,
                            )
                        }
                    }
                } catch (error: WaaFailure) {
                    when (error) {
                        is WaaFailure.RegionUnsupported, is WaaFailure.VerificationRequired, is WaaFailure.AuthRequired, is WaaFailure.NotSignedIn ->
                            throw mapWaaFailure(error)
                        else -> logs.log("Session", "[${account.label}] 读取 AI Studio 页面元数据失败，将沿用默认参数：${error.message}", LogLevel.WARN)
                    }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    checkUsable(account)
                    logs.log("Session", "[${account.label}] 读取 AI Studio 页面元数据异常：${error.message}", LogLevel.WARN)
                }

                val effectiveApiKey = metadata.apiKey.ifBlank { fallbackApiKey }
                pendingTermsApiKey = effectiveApiKey
                val nextHeaders = metadata.headers.toMutableMap()
                nextHeaders["x-aistudio-visit-id"] = waaVisitId

                try {
                    val logCtx = waaClient.fetchLoggingContext(currentAuthUser, effectiveApiKey, waaVisitId, userAgent, cookieBridge)
                    checkUsable(account)
                    if (logCtx.extensionHeader.isNotEmpty()) {
                        nextHeaders["x-goog-ext-519733851-bin"] = logCtx.extensionHeader
                    }
                    pendingTerms = logCtx.pendingTerms
                } catch (error: WaaFailure) {
                    when (error) {
                        is WaaFailure.RegionUnsupported, is WaaFailure.VerificationRequired, is WaaFailure.AuthRequired, is WaaFailure.NotSignedIn ->
                            throw mapWaaFailure(error)
                        else -> logs.log("Session", "[${account.label}] GetLoggingContext 失败：${error.message}", LogLevel.WARN)
                    }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    checkUsable(account)
                    logs.log("Session", "[${account.label}] GetLoggingContext 异常：${error.message}", LogLevel.WARN)
                }

                if (pendingTerms != null) {
                    ready = false
                    signerReady.value = false
                    metadata = metadata.copy(
                        headers = metadata.headers - setOf("x-aistudio-visit-id", "x-goog-ext-519733851-bin"),
                    )
                    pendingHeadersToCommit = nextHeaders.toMap()
                } else {
                    metadata = metadata.copy(headers = nextHeaders.toMap())
                }
            }

            suspend fun fetchChallengeAndInterpreter(refresh: Pair<String, String>?): Pair<WaaSessionChallenge, String> {
                val challenge = try {
                    waaClient.createChallenge(
                        currentAuthUser,
                        refresh,
                        userAgent,
                        cookieBridge,
                        onRawExchange = { exchange ->
                            if (state.snapshot.config.saveCaptures && captures != null) {
                                captures.save(
                                    CapturedTraffic(
                                        summary = CaptureSummary(
                                            id = UUID.randomUUID().toString(),
                                            category = CaptureCategory.CONTROL,
                                            method = "POST",
                                            clientPath = "/\$rpc/Waa/Create",
                                            protocolKind = ApiProtocol.DEBUG.label,
                                            model = "Waa/Create",
                                            accountLabel = state.account(account.id)?.label ?: account.label,
                                            httpStatus = exchange.statusCode,
                                            durationMs = exchange.elapsedMs,
                                            errorMessage = exchange.errorMessage,
                                        ),
                                        clientRequestBody = exchange.requestBody,
                                        upstreamRawResponse = exchange.rawResponseBody,
                                        clientRawResponse = exchange.decodedResponseBody,
                                        clientMergedResponse = exchange.decodedResponseBody,
                                    ),
                                )
                            }
                        },
                    )
                } catch (error: WaaFailure) {
                    throw mapWaaFailure(error)
                }
                checkUsable(account)

                val interpreterSource = try {
                    waaClient.loadInterpreter(challenge, userAgent, cookieBridge, waaCache)
                } catch (error: WaaFailure) {
                    throw mapWaaFailure(error)
                }
                checkUsable(account)
                return challenge to interpreterSource
            }

            val (challenge, interpreterSource) = if (refreshMaterial != null) {
                try {
                    fetchChallengeAndInterpreter(refreshMaterial)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    if (error is RegionPaused || error is VerificationRequiredFailure || error is AuthRequiredFailure || error is RendererGone) {
                        throw error
                    }
                    checkUsable(account)
                    waaScriptDigest = null
                    logs.log("Session", "[${account.label}] WAA 增量续签不可用，回退全量拉取 Challenge：${error.message}", LogLevel.WARN)
                    fetchChallengeAndInterpreter(null)
                }
            } else {
                fetchChallengeAndInterpreter(null)
            }

            val flags = WaaProtocol.decodeBootstrapFlags(challenge.bootstrapPayload)
            val initExpr = WaaShellBridge.initVmExpression(
                scriptDigest = challenge.scriptDigest,
                interpreterSource = interpreterSource,
                entryGlobal = challenge.entryGlobal,
                bytecode = challenge.bytecode,
                flags = flags,
            )
            call(initExpr, "WAA VM 初始化", 20_000)
            checkUsable(account)
            requireOpen()

            if (pendingTerms != null) {
                try {
                    val termsProof = snapshotWaa(pendingTerms.signingDigest, "")
                    val acceptBody = pendingTerms.payloadJson(termsProof)
                    waaClient.submitAcceptTerms(
                        currentAuthUser,
                        pendingTermsApiKey,
                        waaVisitId,
                        acceptBody,
                        userAgent,
                        cookieBridge,
                        loggingExtensionHeader = pendingHeadersToCommit?.get("x-goog-ext-519733851-bin"),
                    )
                    checkUsable(account)
                    pendingHeadersToCommit?.let { metadata = metadata.copy(headers = it) }
                    logs.log("Session", "[${account.label}] 已自动确认 AI Studio 使用条款")
                } catch (error: WaaFailure) {
                    when (error) {
                        is WaaFailure.RegionUnsupported, is WaaFailure.VerificationRequired, is WaaFailure.AuthRequired, is WaaFailure.NotSignedIn ->
                            throw mapWaaFailure(error)
                        else -> {
                            val detail = "自动确认 AI Studio 使用条款失败：${error.message}"
                            logs.log("Session", "[${account.label}] $detail", LogLevel.WARN)
                            throw GatewayFailure(502, detail)
                        }
                    }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    if (error is RegionPaused || error is VerificationRequiredFailure || error is AuthRequiredFailure || error is RendererGone) {
                        throw error
                    }
                    checkUsable(account)
                    val detail = "自动确认 AI Studio 使用条款失败：${error.message ?: error.javaClass.simpleName}"
                    logs.log("Session", "[${account.label}] $detail", LogLevel.WARN)
                    throw GatewayFailure(502, detail)
                }
            }

            checkUsable(account)
            requireOpen()

            waaScriptDigest = challenge.scriptDigest
            waaExpiresAt = System.currentTimeMillis() + WaaProtocol.VM_LIFETIME_MS
            signerReady.value = true
            ready = true
            setStatus(account.id, "WAA 已就绪")
            logs.log("Session", "[${account.label}] WAA 桥接已就绪（解释器 ${challenge.scriptDigest.take(8)}，progLen=${challenge.bytecode.length}）")
            return metadata
        }

        private suspend fun snapshotWaa(digest: String, promptSample: String, allowUnbound: Boolean = false): String {
            checkUsable(account)
            val step = if (allowUnbound) "WAA 续签快照计算" else "WAA 签名计算"
            val result = call(WaaShellBridge.snapshotExpression(digest, promptSample), step, 20_000)
            checkUsable(account)
            requireOpen()
            val proof = result.optString("proof")
            if (allowUnbound) {
                if (proof.isEmpty()) throw GatewayFailure(502, "WAA 快照为空。")
                return proof
            }
            if (!proof.startsWith('!')) {
                val detail = WaaShellBridge.classifyInvalidProof(proof)
                logs.log("Session", "[${account.label}] WAA snapshot 返回无效值（$detail）", LogLevel.WARN)
                throw GatewayFailure(502, "WAA 签名结果无效。")
            }
            return proof
        }

        private suspend fun mapWaaFailure(error: WaaFailure): GatewayFailure = when (error) {
            is WaaFailure.RegionUnsupported -> {
                val msg = error.message.orEmpty().ifBlank { Playground.REGION_PAUSE_NOTICE }
                onRegionPaused(msg)
                RegionPaused(msg)
            }
            is WaaFailure.VerificationRequired -> {
                val msg = error.message.orEmpty().ifBlank { "Google 账号需要验证后才能继续使用。" }
                state.updateAccount(account.id, account.revision) { current ->
                    if (!isEditing(account.id)) current.copy(verification = msg) else current
                }
                VerificationRequiredFailure(msg)
            }
            is WaaFailure.AuthRequired, is WaaFailure.NotSignedIn ->
                AuthRequiredFailure(error.message.orEmpty().ifBlank { "当前账号登录已失效，请重新登录 Google 账号。" })
            is WaaFailure.HttpFailure -> if (error.statusCode == 403) {
                GatewayFailure(403, error.message.orEmpty().ifBlank { "WAA 初始化被拒绝。" })
            } else {
                GatewayFailure(502, error.message.orEmpty().ifBlank { "WAA 初始化失败。" })
            }
            else -> GatewayFailure(502, error.message.orEmpty().ifBlank { "WAA 初始化失败。" })
        }

        suspend fun inspect(): PageMetadata {
            if (!alive) return PageMetadata()
            val url = Uri.parse(view.url.orEmpty())
            if (!studio(url)) return PageMetadata()
            val index = url.pathSegments.let { segs ->
                when {
                    segs.firstOrNull() == "u" -> segs.getOrNull(1)?.toIntOrNull()?.takeIf { it >= 0 }
                    segs.firstOrNull() == "prompts" -> 0
                    else -> null
                }
            }
            val fallback = PageMetadata(authUser = index)
            if (!pageHook || loading.value || failure.value != null) return fallback
            return try {
                readMetadata(call("window.__ggSignerBridge.status()")).let { it.copy(authUser = it.authUser ?: index) }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                fallback
            }
        }

        suspend fun sign(digest: String, reload: Boolean): String {
            suspend fun signDocument(forceReload: Boolean): String {
                val result = onReadyDocument(forceReload) {
                    if (forceReload || !signed) initializeDocument(forceReload)
                    call("await window.__ggSignerBridge.signDigest(${JSONObject.quote(digest)})", "网页签名计算")
                }
                val proof = result.optString("proof").takeIf { it.startsWith('!') } ?: throw GatewayFailure(502, "网页签名结果无效。")
                metadata = readMetadata(result)
                signerReady.value = true
                return proof
            }
            return try {
                signDocument(reload)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                if (reload || error is RegionPaused || error is VerificationRequiredFailure || error is AuthRequiredFailure || error is RendererGone) {
                    throw error
                }
                checkUsable(account)
                logs.log("Session", "[${account.label}] 网页签名异常，重载页面后重试：${error.message}", LogLevel.WARN)
                signDocument(true)
            }
        }

        suspend fun bootstrap(reload: Boolean): PageMetadata = onReadyDocument(reload) { initializeDocument(reload) }

        private suspend fun initializeDocument(reload: Boolean = false): PageMetadata {
            val result = call("await window.__ggSignerBridge.bootstrap($reload)", "网页签名初始化")
            if (!result.optBoolean("ok")) throw GatewayFailure(502, result.optString("error", "页面初始化失败。"))
            metadata = readMetadata(result)
            signerReady.value = true
            return metadata
        }

        private suspend fun <T> onReadyDocument(reload: Boolean, work: suspend () -> T): T {
            if (reload || !requested || failure.value != null || navigation.value.failed) {
                load()
            }
            while (true) {
                val document = navigation.first { it.ready != null || !alive }
                requireOpen()
                failure.value?.let { throw GatewayFailure(502, it) }
                val location = document.ready.orEmpty()
                if (location.isEmpty()) throw GatewayFailure(502, failure.value ?: "页面加载失败。")
                val uri = Uri.parse(location)
                if (!studio(uri)) {
                    if (googleLoginHost(uri.host.orEmpty(), "accounts")) throw AuthRequiredFailure("Google 账号尚未登录。")
                    if (uri.host == "www.google.com" && uri.path?.startsWith("/sorry/") == true) {
                        throw GatewayFailure(502, "Google 登录需要在账号网页中完成验证。")
                    }
                    navigation.first { it != document || !alive }
                    continue
                }
                try {
                    return work()
                } catch (change: PageChanged) {
                    navigation.first { it.id > change.from || !alive }
                }
            }
        }

        private suspend fun call(expression: String, step: String = "读取网页状态", timeoutMs: Long? = null): JSONObject {
            val diagnostics = activeDiagnostics ?: UpstreamDiagnostics(logs, account.id)
            diagnostics.step(step)
            val started = System.nanoTime()
            val initial = appState()
            try {
                if (timeoutMs == null) return evaluate(expression)
                return withTimeoutOrNull(timeoutMs) { evaluate(expression) } ?: run {
                    diagnostics.timeout("$step 等待 WebView 返回超时", elapsed(started), appTransition(initial))
                    throw GatewayFailure(502, "$step 等待 WebView 返回超时。")
                }
            } catch (error: ScriptCallFailure) {
                val detail = "$step 失败：" + error.message
                diagnostics.warn(detail + " elapsedMs=" + elapsed(started) + " appState=" + appTransition(initial))
                throw GatewayFailure(502, detail)
            }
        }

        private suspend fun evaluate(expression: String): JSONObject {
            requireOpen()
            val document = navigation.value
            val currentUrl = view.url.orEmpty()
            val validOrigin = if (waaShell) isWaaShellUrl(currentUrl) else studio(Uri.parse(currentUrl))
            if (document.ready == null || !validOrigin) throw PageChanged(document.id)
            val id = UUID.randomUUID().toString()
            val pending = CompletableDeferred<JSONObject>()
            waiting[id] = pending
            val invocation = """
                (async () => {
                  const requestId = ${JSONObject.quote(id)};
                  try {
                    const result = await ($expression);
                    window.androidPG.postMessage(JSON.stringify({requestId, result}));
                  } catch (error) {
                    ${ScriptDiagnostics.failureHandler}
                  }
                })();
            """.trimIndent()
            return try {
                view.evaluateJavascript(invocation, null)
                pending.await().also { result ->
                    if (navigation.value.id != document.id || result.optBoolean("navigating")) throw PageChanged(document.id)
                }
            } finally { waiting.remove(id) }
        }

        private fun isWaaShellUrl(url: String): Boolean = url == "about:blank" || studio(Uri.parse(url))

        private fun readMetadata(data: JSONObject): PageMetadata {
            val raw = data.optJSONObject("templateHeaders")
            var detectedTier = AccountTier.UNKNOWN
            val headers = buildMap {
                if (raw != null) {
                    for (key in raw.keys()) {
                        val value = raw.optString(key)
                        if (key.equals("x-aistudio-g1-tier", ignoreCase = true)) {
                            val parsed = AccountTier.fromHeader(value)
                            if (parsed != AccountTier.UNKNOWN) detectedTier = parsed
                            if (value.trim().equals("TIER0", ignoreCase = true)) continue
                        }
                        put(key, value)
                    }
                }
            }
            return PageMetadata(
                authUser = data.optString("authuser").toIntOrNull()?.takeIf { it >= 0 },
                email = data.optString("email").takeIf { '@' in it }.orEmpty(),
                apiKey = data.optString("apiKey"),
                headers = headers,
                detectedTier = detectedTier,
            )
        }

        private fun reject(error: Exception) {
            waiting.values.forEach { it.completeExceptionally(error) }
            waiting.clear()
        }

        fun requireOpen() {
            closedWith?.let { throw it }
        }

        fun destroy(error: Exception, rendererGone: Boolean = false) {
            if (!alive) return
            closedWith = error
            open.value = false
            detectedLogin.value = false
            clearSignerReady()
            reject(error)
            failure.value = error.message
            navigation.value = Navigation(navigation.value.id + 1, ready = "")
            loading.value = false
            (view.parent as? ViewGroup)?.removeView(view)
            viewContext.baseContext = app
            if (!rendererGone) {
                if (waaShell) runCatching { view.evaluateJavascript(WaaShellBridge.SHUTDOWN_EXPRESSION, null) }
                view.stopLoading()
            }
            view.destroy()
        }

        private inner class PageClient : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? =
                if (compatibilityShell) interceptCompatibilityShellRequest(request) else null

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                if (!request.isForMainFrame || allowsNavigation(request.url)) return false
                if (alive && (loading.value || navigation.value.ready.isNullOrEmpty())) fail("网页跳转到了未支持的地址。")
                return true
            }

            override fun onPageStarted(view: WebView, url: String, favicon: android.graphics.Bitmap?) {
                if (!alive) return
                beginNavigation(url)
                if (!allowsNavigation(Uri.parse(url))) {
                    view.stopLoading()
                    fail("网页跳转到了未支持的地址。")
                }
            }

            override fun onPageCommitVisible(view: WebView, url: String) {
                val document = navigation.value
                val committed = Uri.parse(url)
                if (!alive || !document.hasStarted || document.failed || !allowsNavigation(committed)) return
                navigation.value = document.copy(committed = url)
                Handler(Looper.getMainLooper()).post {
                    if (!alive || navigation.value.id != document.id || navigation.value.failed || navigation.value.ready != null) return@post
                    val currentUrl = view.url ?: url
                    val current = Uri.parse(currentUrl)
                    val sameHost = if (waaShell) isWaaShellUrl(currentUrl) else current.host == committed.host
                    if (!sameHost || !allowsNavigation(current)) return@post
                    navigation.value = navigation.value.copy(ready = currentUrl)
                    updateLoginStatus()
                    loading.value = false
                }
            }

            override fun onPageFinished(view: WebView, url: String) {
                // Angular can replace the visible URL without starting a new document.
                val document = navigation.value
                if (!alive || !document.hasStarted || document.failed) return
                val currentUrl = view.url ?: url
                if (!allowsNavigation(Uri.parse(currentUrl))) return
                navigation.value = document.copy(ready = currentUrl)
                updateLoginStatus()
                loading.value = false
            }

            override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
                if (url != null && allowsNavigation(Uri.parse(url))) updateLoginStatus()
            }

            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                if (request.isForMainFrame && isCurrent(request.url.toString())) fail("页面加载失败：${error.description}")
            }

            override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, errorResponse: WebResourceResponse) {
                if (request.isForMainFrame && isCurrent(request.url.toString())) {
                    fail("页面加载失败（HTTP ${errorResponse.statusCode}）。", allowDisplay = login || standaloneDisplay || displays > 0)
                }
            }

            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                val activeWork = references > 0 || displays > 0 || login
                val reason = RendererGone()
                if (pages[account.profileName] === this@SignerPage) pages.remove(account.profileName)
                destroy(reason, rendererGone = true)
                loginDrafts.values.firstOrNull { it.page === this@SignerPage }?.let { draft ->
                    loginDrafts.remove(draft.id)
                    draft.activeExport?.cancel()
                    scope.launch(Dispatchers.Main) { closeLogin(draft, reason) }
                }
                if (!login && !standaloneDisplay) {
                    ready = pages.values.any { it.signed }
                    setStatus(account.id, null)
                }
                daemonSignal()
                if (activeWork) {
                    val diagnostics = activeDiagnostics ?: UpstreamDiagnostics(logs, account.id)
                    diagnostics.warn("网页渲染进程已退出 crashed=" + detail.didCrash() + " appState=" + appState())
                } else {
                    logs.log("Session", "[${account.label}] 网页渲染进程已空闲回收（下次调用自动唤醒）", LogLevel.INFO)
                }
                return true
            }

            private fun fail(message: String, allowDisplay: Boolean = false) {
                failure.value = message
                navigation.value = navigation.value.copy(ready = "", failed = !allowDisplay)
                loading.value = false
                reject(GatewayFailure(502, message))
                clearSignerReady()
                if (!login && !standaloneDisplay) setStatus(account.id, null)
            }

            private fun isCurrent(url: String): Boolean = alive && navigation.value.hasStarted &&
                (url == navigation.value.started || url == navigation.value.committed || url == view.url)
        }

        private fun beginNavigation(url: String? = null) {
            val previous = navigation.value
            navigation.value = Navigation(previous.id + 1, started = url, hasStarted = url != null)
            clearSignerReady()
            if (!login && !standaloneDisplay) setStatus(account.id, "连接中")
            failure.value = null
            loading.value = true
            reject(PageChanged(previous.id))
        }

        private fun clearSignerReady() {
            if (!signed) return
            signerReady.value = false
            if (!login && !standaloneDisplay) ready = pages.values.any { it.signed }
        }

        private fun allowsNavigation(uri: Uri): Boolean {
            if (waaShell) return uri.toString() == "about:blank" || studio(uri)
            if (studio(uri)) return true
            if (uri.scheme != "https" || uri.port !in setOf(-1, 443) || uri.userInfo != null) return false
            val host = uri.host.orEmpty()
            if (googleLoginHost(host, "accounts") || googleLoginHost(host, "consent")) return true
            if (host == "accounts.youtube.com" || host == "gds.google.com") return true
            if (host == "www.google.com" && uri.path?.startsWith("/sorry/") == true) return true
            if (!login && !standaloneDisplay && displays == 0) return false
            return when (host) {
                "myaccount.google.com" -> true
                "www.google.com", "www.recaptcha.net", "recaptcha.net" -> uri.path?.startsWith("/recaptcha/") == true
                else -> false
            }
        }
    }

    private fun studio(uri: Uri): Boolean = uri.scheme == "https" && uri.host == "aistudio.google.com" && uri.port in setOf(-1, 443) && uri.userInfo == null

    private fun interceptCompatibilityShellRequest(request: WebResourceRequest): WebResourceResponse? {
        val url = request.url
        val accept = request.requestHeaders?.entries
            ?.firstOrNull { it.key.equals("Accept", ignoreCase = true) }?.value
        return when (
            WaaShellBridge.classifyCompatibilityShellRequest(
                scheme = url.scheme,
                host = url.host,
                port = url.port,
                userInfo = url.userInfo,
                path = url.path,
                method = request.method,
                isForMainFrame = request.isForMainFrame,
                acceptHeader = accept,
            )
        ) {
            WaaShellBridge.CompatibilityShellDecision.PASS_LOCAL -> null
            WaaShellBridge.CompatibilityShellDecision.SYNTHETIC_SANDBOX_HTML -> WebResourceResponse(
                "text/html",
                "utf-8",
                200,
                "OK",
                WaaShellBridge.SANDBOX_FRAME_HEADERS,
                ByteArrayInputStream(WaaShellBridge.SANDBOX_FRAME_HTML.toByteArray(Charsets.UTF_8)),
            )
            WaaShellBridge.CompatibilityShellDecision.BLOCK_EMPTY -> WebResourceResponse(
                "text/plain",
                "utf-8",
                204,
                "No Content",
                mapOf("Cache-Control" to "no-store"),
                ByteArrayInputStream(ByteArray(0)),
            )
        }
    }

    private fun alignWebViewClientIdentity(settings: WebSettings, browserAgent: String) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA)) return
        runCatching {
            val current = WebSettingsCompat.getUserAgentMetadata(settings)
            val existingBrands = current.brandVersionList.map {
                BrowserUserAgent.ClientHintBrand(it.brand, it.majorVersion, it.fullVersion)
            }
            val alignedBrands = BrowserUserAgent.alignClientHintBrands(existingBrands, browserAgent)
            if (alignedBrands.isNotEmpty() && alignedBrands != existingBrands) {
                val brandList = alignedBrands.map {
                    UserAgentMetadata.BrandVersion.Builder()
                        .setBrand(it.brand)
                        .setMajorVersion(it.majorVersion)
                        .setFullVersion(it.fullVersion)
                        .build()
                }
                val updated = UserAgentMetadata.Builder(current)
                    .setBrandVersionList(brandList)
                    .build()
                WebSettingsCompat.setUserAgentMetadata(settings, updated)
            }
        }
    }

    companion object {
        private const val WAA_BRIDGE_MAX_ACTIVE_WEBVIEWS = 6
        private const val generationUrl = "${Playground.RPC}/GenerateContent"
    }
}

// Regional Google domains from https://www.google.com/supported_domains.
private val googleDomainSuffixes = """
    ad ae al am as at az ba be bf bg bi bj bs bt by ca cat cd cf cg ch ci cl cm cn co.ao co.bw co.ck co.cr
    co.id co.il co.in co.jp co.ke co.kr co.ls co.ma co.mz co.nz co.th co.tz co.ug co.uk co.uz co.ve co.vi
    co.za co.zm co.zw com com.af com.ag com.ar com.au com.bd com.bh com.bn com.bo com.br com.bz com.co
    com.cu com.cy com.do com.ec com.eg com.et com.fj com.gh com.gi com.gt com.hk com.jm com.kh com.kw com.lb
    com.ly com.mm com.mt com.mx com.my com.na com.ng com.ni com.np com.om com.pa com.pe com.pg com.ph com.pk
    com.pr com.py com.qa com.sa com.sb com.sg com.sl com.sv com.tj com.tr com.tw com.ua com.uy com.vc com.vn
    cv cz de dj dk dm dz ee es fi fm fr ga ge gg gl gm gr gy hn hr ht hu ie im iq is it je jo kg ki kz la li
    lk lt lu lv md me mg mk ml mn mu mv mw ne nl no nr nu pl pn ps pt ro rs ru rw sc se sh si sk sm sn so sr
    st td tg tl tm tn to tt vu ws
""".trim().split(Regex("\\s+")).toSet()

private fun googleLoginHost(host: String, service: String): Boolean {
    val prefix = "$service.google."
    return host.startsWith(prefix) && host.removePrefix(prefix) in googleDomainSuffixes
}

internal tailrec fun Context.activityContext(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.activityContext()
    else -> null
}
