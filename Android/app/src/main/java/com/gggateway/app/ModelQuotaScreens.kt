package com.gggateway.app

import android.content.ClipboardManager
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.List
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.KeyboardArrowUp
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.gggateway.gateway.Account
import com.gggateway.gateway.AccountTier
import com.gggateway.gateway.Catalog
import com.gggateway.gateway.ModelCycleUsage
import com.gggateway.gateway.ModelQuotaCap
import com.gggateway.gateway.ModelQuotaFormatting
import com.gggateway.gateway.ModelQuotaRowStat
import com.gggateway.gateway.ModelQuotaStore
import com.gggateway.gateway.QuotaDay
import com.gggateway.gateway.QuotaImportDiffItem
import com.gggateway.gateway.QuotaImportPreview
import com.gggateway.gateway.QuotaPeriod
import com.gggateway.gateway.QuotaRestrictionKind
import kotlinx.coroutines.delay
import java.time.Instant

internal enum class AccountSegment(val label: String) {
    ACCOUNTS("账号"),
    MODELS("模型额度"),
}

@Composable
internal fun QuotaHatchProgressBar(
    solid: Double,
    locked: Double,
    cap: Double,
    rawRatio: Double,
    isRowRestricted: Boolean,
    isLarge: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val barHeight = if (isLarge) 6.dp else 5.dp
    val dark = isBridgeDarkTheme()
    val trackColor = progressTrackColor()
    val surfaceColor = MaterialTheme.colorScheme.surface
    val dangerColor = MaterialTheme.colorScheme.error
    val warningColor = MaterialTheme.colorScheme.tertiary
    val successColor = positive()

    val solidFraction = if (cap <= 0.0 || solid <= 0.0) 0f else {
        (solid / cap).coerceIn(0.02, 1.0).toFloat()
    }
    val lockedFraction = if (cap <= 0.0 || locked <= 0.0) 0f else {
        (locked / cap).coerceIn(0.0, (1.0 - solidFraction).coerceAtLeast(0.0)).toFloat()
    }
    val effectiveRatio = if (cap > 0.0) (solid + locked) / cap else 0.0
    val solidColor = when {
        isRowRestricted -> dangerColor
        rawRatio >= 0.8 || effectiveRatio >= 0.8 -> warningColor
        else -> successColor
    }

    Canvas(modifier.fillMaxWidth().height(barHeight).clip(CircleShape)) {
        drawRect(trackColor)
        val totalW = size.width
        val h = size.height
        if (cap < 0.0) {
            val fillTint = if (!isRowRestricted) {
                if (dark) Color.White.copy(alpha = 0.055f) else Color.Black.copy(alpha = 0.045f)
            } else {
                dangerColor.copy(alpha = if (dark) 0.16f else 0.15f)
            }
            val strokeTint = if (!isRowRestricted) {
                if (dark) Color.White.copy(alpha = 0.24f) else Color(0xFF111318).copy(alpha = 0.20f)
            } else {
                dangerColor.copy(alpha = if (dark) 0.76f else 0.72f)
            }
            clipRect(left = 0f, top = 0f, right = totalW, bottom = h) {
                drawRect(color = fillTint, topLeft = Offset.Zero, size = Size(totalW, h))
                val pitch = 5.dp.toPx()
                val stroke = 2.3.dp.toPx()
                var x = -h - pitch
                val endX = totalW + h + pitch
                while (x < endX) {
                    drawLine(
                        color = strokeTint,
                        start = Offset(x, h + 1f),
                        end = Offset(x + h + 2f, -1f),
                        strokeWidth = stroke,
                        cap = StrokeCap.Butt,
                    )
                    x += pitch
                }
            }
            return@Canvas
        }

        val solidW = totalW * solidFraction
        val lockedW = totalW * lockedFraction
        val sepW = if (solidW > 0f && lockedW > 0f) 1.dp.toPx() else 0f

        if (solidW > 0f) {
            drawRect(color = solidColor, topLeft = Offset.Zero, size = Size(solidW, h))
        }
        if (sepW > 0f) {
            drawRect(color = surfaceColor, topLeft = Offset(solidW, 0f), size = Size(sepW, h))
        }
        if (lockedW > sepW) {
            val hatchLeft = solidW + sepW
            val hatchWidth = lockedW - sepW
            clipRect(left = hatchLeft, top = 0f, right = hatchLeft + hatchWidth, bottom = h) {
                drawRect(
                    color = dangerColor.copy(alpha = if (dark) 0.16f else 0.15f),
                    topLeft = Offset(hatchLeft, 0f),
                    size = Size(hatchWidth, h),
                )
                val pitch = 5.dp.toPx()
                val stroke = 2.3.dp.toPx()
                var x = hatchLeft - h - pitch
                val endX = hatchLeft + hatchWidth + h + pitch
                while (x < endX) {
                    drawLine(
                        color = dangerColor.copy(alpha = if (dark) 0.76f else 0.72f),
                        start = Offset(x, h + 1f),
                        end = Offset(x + h + 2f, -1f),
                        strokeWidth = stroke,
                        cap = StrokeCap.Butt,
                    )
                    x += pitch
                }
            }
        }
    }
}

@Composable
internal fun QuotaDualRow(
    title: String,
    isModelTitle: Boolean,
    tierBadge: AccountTier? = null,
    calls: Int,
    tokens: Long,
    capRequests: Int,
    capTokens: Long,
    solidRequests: Int,
    lockedRequests: Int,
    solidTokens: Long,
    lockedTokens: Long,
    exactCalls: Double? = null,
    exactTokens: Double? = null,
    exactCapRequests: Double? = null,
    exactCapTokens: Double? = null,
    exactSolidRequests: Double? = null,
    exactLockedRequests: Double? = null,
    exactSolidTokens: Double? = null,
    exactLockedTokens: Double? = null,
    remainingRequests: Int,
    restriction: QuotaRestrictionKind,
    overCapWithoutRestriction: Boolean,
    retryableAfterLimit: Boolean = false,
    isPreviousPeriod: Boolean,
    showsUnusedHint: Boolean = false,
    showsChevron: Boolean = true,
    onClick: (() -> Unit)? = null,
) {
    val colors = MaterialTheme.colorScheme
    val isRestricted = restriction != QuotaRestrictionKind.NONE
    val effCapReq = exactCapRequests ?: capRequests.toDouble()
    val effCapTok = exactCapTokens ?: capTokens.toDouble()
    val effSolidReq = exactSolidRequests ?: solidRequests.toDouble()
    val effLockedReq = exactLockedRequests ?: lockedRequests.toDouble()
    val effSolidTok = exactSolidTokens ?: solidTokens.toDouble()
    val effLockedTok = exactLockedTokens ?: lockedTokens.toDouble()
    val rawReqRatio = if (effCapReq > 0.0) (exactCalls ?: calls.toDouble()) / effCapReq else 0.0
    val rawTokRatio = if (effCapTok > 0.0) (exactTokens ?: tokens.toDouble()) / effCapTok else 0.0
    val effReqRatio = if (effCapReq > 0.0) (effSolidReq + effLockedReq) / effCapReq else 0.0
    val effTokRatio = if (effCapTok > 0.0) (effSolidTok + effLockedTok) / effCapTok else 0.0

    val reqValueTone: Color? = when {
        isRestricted -> if (restriction == QuotaRestrictionKind.REQUESTS || restriction == QuotaRestrictionKind.BOTH) colors.error else null
        rawReqRatio >= 0.8 || effReqRatio >= 0.8 -> colors.tertiary
        else -> null
    }
    val tokValueTone: Color? = when {
        isRestricted -> if (restriction == QuotaRestrictionKind.TOKENS || restriction == QuotaRestrictionKind.BOTH) colors.error else null
        rawTokRatio >= 0.8 || effTokRatio >= 0.8 -> colors.tertiary
        else -> null
    }

    val rowModifier = if (onClick != null) {
        Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onClick)
    } else {
        Modifier.fillMaxWidth()
    }

    Row(
        modifier = rowModifier.padding(
            start = 13.dp,
            end = if (showsChevron) 10.dp else 13.dp,
            top = 11.dp,
            bottom = 11.dp,
        ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(7.dp)) {
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Row(
                    Modifier.weight(1f),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        title,
                        style = if (isModelTitle) {
                            MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace)
                        } else {
                            MaterialTheme.typography.bodyMedium
                        },
                        fontWeight = FontWeight.SemiBold,
                        color = colors.onSurface,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (tierBadge != null && tierBadge != AccountTier.UNKNOWN) {
                        Badge(tierBadge.label, tierColor(tierBadge))
                    }
                }
                QuotaRightHeadline(
                    calls = calls,
                    remainingRequests = remainingRequests,
                    isRestricted = isRestricted,
                    retryableAfterLimit = retryableAfterLimit,
                    overCapWithoutRestriction = overCapWithoutRestriction,
                    isPreviousPeriod = isPreviousPeriod,
                    showsUnusedHint = showsUnusedHint,
                )
            }

            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(11.dp),
            ) {
                QuotaGaugeColumn(
                    label = "次数",
                    usedText = number(calls),
                    capText = if (capRequests < 0) "-" else number(capRequests),
                    tone = reqValueTone,
                    solid = effSolidReq,
                    locked = effLockedReq,
                    cap = effCapReq,
                    rawRatio = rawReqRatio,
                    isRestricted = isRestricted,
                    modifier = Modifier.weight(1f),
                )
                Box(
                    Modifier
                        .width(0.5.dp)
                        .height(22.dp)
                        .background(colors.outlineVariant),
                )
                QuotaGaugeColumn(
                    label = "Token",
                    usedText = ModelQuotaFormatting.compactTokens(tokens),
                    capText = if (capTokens < 0L) "-" else ModelQuotaFormatting.compactTokens(capTokens),
                    tone = tokValueTone,
                    solid = effSolidTok,
                    locked = effLockedTok,
                    cap = effCapTok,
                    rawRatio = rawTokRatio,
                    isRestricted = isRestricted,
                    modifier = Modifier.weight(1f),
                )
            }
        }

        if (showsChevron) {
            Icon(
                Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                contentDescription = null,
                modifier = Modifier.size(16.dp),
                tint = colors.outline,
            )
        }
    }
}

@Composable
private fun QuotaRightHeadline(
    calls: Int,
    remainingRequests: Int,
    isRestricted: Boolean,
    retryableAfterLimit: Boolean,
    overCapWithoutRestriction: Boolean,
    isPreviousPeriod: Boolean,
    showsUnusedHint: Boolean,
) {
    val colors = MaterialTheme.colorScheme
    val numStyle = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum")
    when {
        isPreviousPeriod -> Text(
            number(calls),
            style = numStyle,
            fontWeight = FontWeight.SemiBold,
            color = if (isRestricted) colors.error else colors.onSurface,
        )
        isRestricted -> Text(
            "0",
            style = numStyle,
            fontWeight = FontWeight.SemiBold,
            color = colors.error,
        )
        remainingRequests < 0 -> if (showsUnusedHint && calls == 0) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Text("未使用", style = MaterialTheme.typography.labelSmall, color = colors.outline)
                Text("未知", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.SemiBold, color = colors.onSurfaceVariant)
            }
        } else {
            Text(
                "未知",
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurfaceVariant,
            )
        }
        showsUnusedHint && calls == 0 -> Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            Text("未使用", style = MaterialTheme.typography.labelSmall, color = colors.outline)
            Text(number(remainingRequests), style = numStyle, fontWeight = FontWeight.SemiBold, color = colors.onSurface)
        }
        else -> Text(
            number(remainingRequests),
            style = numStyle,
            fontWeight = FontWeight.SemiBold,
            color = if (overCapWithoutRestriction && remainingRequests == 0) colors.tertiary else colors.onSurface,
        )
    }
}

@Composable
private fun QuotaGaugeColumn(
    label: String,
    usedText: String,
    capText: String,
    tone: Color?,
    solid: Double,
    locked: Double,
    cap: Double,
    rawRatio: Double,
    isRestricted: Boolean,
    isLarge: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val colors = MaterialTheme.colorScheme
    Column(modifier, verticalArrangement = Arrangement.spacedBy(if (isLarge) 5.dp else 4.dp)) {
        Row(
            Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text(label, style = MaterialTheme.typography.labelSmall, color = colors.outline)
            Spacer(Modifier.weight(1f))
            val ratioString = buildAnnotatedString {
                withStyle(SpanStyle(fontWeight = FontWeight.SemiBold, color = tone ?: colors.onSurface)) {
                    append(usedText)
                }
                withStyle(SpanStyle(color = tone ?: colors.onSurfaceVariant)) {
                    append(" / $capText")
                }
            }
            Text(
                ratioString,
                style = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum"),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        QuotaHatchProgressBar(
            solid = solid,
            locked = locked,
            cap = cap,
            rawRatio = rawRatio,
            isRowRestricted = isRestricted,
            isLarge = isLarge,
        )
    }
}

@Composable
private fun quotaMinuteClock(): Instant {
    val owner = LocalLifecycleOwner.current
    val time by produceState(Instant.now(), owner) {
        owner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (true) {
                val now = System.currentTimeMillis()
                value = Instant.ofEpochMilli(now)
                val waitMs = (60_000L - (now % 60_000L)).coerceIn(1_000L, 60_000L) + 50L
                delay(waitMs)
            }
        }
    }
    return time
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ModelQuotaListContent(
    runtime: BridgeRuntime,
    nav: BridgeNavigation,
    accounts: List<Account>,
    catalogAccounts: List<Account>,
    unsupportedAccountIds: Set<String> = emptySet(),
) {
    var period by rememberSaveable { mutableStateOf(QuotaPeriod.CURRENT) }
    var showsUnused by rememberSaveable { mutableStateOf(false) }
    var selectedModel by rememberSaveable { mutableStateOf<String?>(null) }

    val quotaState by runtime.quotas.state.collectAsStateWithLifecycle()
    val quotaInstant = quotaMinuteClock()
    val currentStart = QuotaDay.start(quotaInstant).toEpochMilli()
    val previousStart = QuotaDay.previousStart(quotaInstant).toEpochMilli()
    val windowStart = if (period.isPrevious) previousStart else currentStart
    val windowEndExclusive = if (period.isPrevious) currentStart else Long.MAX_VALUE

    val records = historyRange(
        runtime,
        since = windowStart,
        untilExclusive = windowEndExclusive,
    )
    val usageMap: Map<String, Map<String, ModelCycleUsage>> = remember(records, windowStart, windowEndExclusive) {
        ModelQuotaStore.aggregateUsage(records, since = windowStart, untilExclusive = windowEndExclusive)
    }
    val accountLabels = remember(records, accounts) {
        buildMap {
            records.forEach { rec ->
                rec.accountId?.let { if (rec.accountLabel.isNotBlank()) putIfAbsent(it, rec.accountLabel) }
                rec.quotaAttempts?.forEach { att ->
                    if (att.accountId.isNotBlank() && att.accountLabel.isNotBlank()) putIfAbsent(att.accountId, att.accountLabel)
                }
            }
            accounts.forEach { put(it.id, it.label) }
        }
    }
    val accountTiers = remember(records, accounts) {
        buildMap {
            records.sortedBy { it.startedAt }.forEach { rec ->
                rec.accountId?.let { if (rec.tier != AccountTier.UNKNOWN) put(it, rec.tier) }
                rec.quotaAttempts?.forEach { att ->
                    if (att.accountId.isNotBlank() && att.tier != AccountTier.UNKNOWN) put(att.accountId, att.tier)
                }
            }
            accounts.forEach { if (it.tier != AccountTier.UNKNOWN) put(it.id, it.tier) }
        }
    }
    val selectableAccounts = remember(accounts, usageMap, accountLabels, accountTiers) {
        val existingIds = accounts.mapTo(HashSet()) { it.id }
        val extra = usageMap.keys.filter { it !in existingIds && usageMap[it]?.isNotEmpty() == true }
            .sortedBy { accountLabels[it].orEmpty() }
            .map { id ->
                val modelMap = usageMap[id]
                val sample = modelMap?.values?.firstOrNull()
                Account(
                    id = id,
                    label = accountLabels[id] ?: sample?.lastKnownLabel?.takeIf { it.isNotBlank() } ?: "历史账号",
                    enabled = false,
                    signedIn = false,
                    tier = ModelCycleUsage.latestTier(modelMap) ?: accountTiers[id] ?: AccountTier.UNKNOWN,
                )
            }
        accounts + extra
    }
    val mergedCatalog = remember(catalogAccounts) {
        Catalog.merge(catalogAccounts)
    }
    val catalogModels = remember(mergedCatalog) {
        mergedCatalog.entries.map { it.model.name }
    }
    val deadlines = remember(accounts) { accounts.flatMap { it.cooldowns.values.map { cd -> cd.until } } }
    val now = deadlineClock(deadlines)

    val scopedId = nav.quotaAccountId?.takeIf { id -> selectableAccounts.any { it.id == id } }
    val scopedAccount = remember(selectableAccounts, scopedId) { selectableAccounts.firstOrNull { it.id == scopedId } }

    val (usedRows, unusedRows) = remember(
        catalogModels, mergedCatalog, accounts, unsupportedAccountIds, accountLabels, accountTiers, usageMap, period, scopedId, now, quotaState,
    ) {
        runtime.quotas.computeModelStats(
            models = catalogModels,
            catalog = mergedCatalog,
            accounts = accounts,
            unsupportedAccountIds = unsupportedAccountIds,
            accountLabels = accountLabels,
            accountTiers = accountTiers,
            usageByAccount = usageMap,
            period = period,
            scopedAccountId = scopedId,
            now = now,
            current = quotaState,
        )
    }

    val colors = MaterialTheme.colorScheme

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            QuotaScopeControls(
                poolCount = accounts.size,
                selectableAccounts = selectableAccounts,
                scopedAccount = scopedAccount,
                period = period,
                onSelectAccount = { nav.quotaAccountId = it },
                onSelectPeriod = { period = it },
            )
        }

        item {
            Row(
                Modifier.padding(horizontal = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Icon(BridgeIcons.Clock, contentDescription = null, modifier = Modifier.size(14.dp), tint = colors.onSurfaceVariant)
                Text(
                    QuotaDay.cycleRangeText(previous = period.isPrevious, at = quotaInstant),
                    style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
                    color = colors.onSurfaceVariant,
                )
            }
        }

        if (accounts.isEmpty() && usedRows.isEmpty()) {
            item {
                GatewayCard {
                    Text(
                        "添加 Google 账号后即可查看各模型的每日额度余量。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
            }
        } else {
            item {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(
                        Modifier.fillMaxWidth().padding(end = 24.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        SectionTitle("模型")
                        Text(
                            if (period.isPrevious) "调用次数" else "剩余次数",
                            style = MaterialTheme.typography.labelSmall,
                            color = colors.outline,
                        )
                    }

                    Surface(
                        modifier = Modifier.fillMaxWidth().animateContentSize(),
                        shape = MaterialTheme.shapes.large,
                        color = colors.surface,
                        border = BorderStroke(1.dp, colors.outlineVariant),
                    ) {
                        Column(Modifier.fillMaxWidth()) {
                            usedRows.forEachIndexed { idx, row ->
                                if (idx > 0) {
                                    HorizontalDivider(Modifier.padding(start = 13.dp), color = colors.outlineVariant)
                                }
                                QuotaDualRow(
                                    title = row.displayModel,
                                    isModelTitle = true,
                                    calls = row.calls,
                                    tokens = row.tokens,
                                    capRequests = row.capRequests,
                                    capTokens = row.capTokens,
                                    solidRequests = row.solidRequests,
                                    lockedRequests = row.lockedRequests,
                                    solidTokens = row.solidTokens,
                                    lockedTokens = row.lockedTokens,
                                    exactCalls = row.exactCalls,
                                    exactTokens = row.exactTokens,
                                    exactCapRequests = row.exactCapRequests,
                                    exactCapTokens = row.exactCapTokens,
                                    exactSolidRequests = row.exactSolidRequests,
                                    exactLockedRequests = row.exactLockedRequests,
                                    exactSolidTokens = row.exactSolidTokens,
                                    exactLockedTokens = row.exactLockedTokens,
                                    remainingRequests = row.remainingRequests,
                                    restriction = row.restriction,
                                    overCapWithoutRestriction = row.overCapWithoutRestriction,
                                    retryableAfterLimit = row.retryableAfterLimit,
                                    isPreviousPeriod = period.isPrevious,
                                    onClick = { selectedModel = row.upstreamModel },
                                )
                            }

                            if (unusedRows.isNotEmpty()) {
                                if (usedRows.isNotEmpty()) {
                                    HorizontalDivider(Modifier.padding(start = 13.dp), color = colors.outlineVariant)
                                }
                                val prefix = if (usedRows.isEmpty()) "" else "其余 "
                                val cycleWord = if (period.isPrevious) "上一周期" else "本周期"
                                val toggleLabel = if (showsUnused) {
                                    "收起 ${unusedRows.size} 个未使用的模型"
                                } else {
                                    "$prefix${unusedRows.size} 个模型${cycleWord}未使用"
                                }
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 44.dp)
                                        .clickable(role = Role.Button) { showsUnused = !showsUnused }
                                        .padding(horizontal = 13.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                ) {
                                    Text(
                                        toggleLabel,
                                        style = MaterialTheme.typography.bodySmall,
                                        fontWeight = FontWeight.Medium,
                                        color = colors.onSurfaceVariant,
                                    )
                                    Icon(
                                        if (showsUnused) Icons.Outlined.KeyboardArrowUp else Icons.Outlined.KeyboardArrowDown,
                                        contentDescription = null,
                                        modifier = Modifier.size(18.dp),
                                        tint = colors.outline,
                                    )
                                }

                                if (showsUnused) {
                                    unusedRows.forEach { row ->
                                        HorizontalDivider(Modifier.padding(start = 13.dp), color = colors.outlineVariant)
                                        QuotaDualRow(
                                            title = row.displayModel,
                                            isModelTitle = true,
                                            calls = row.calls,
                                            tokens = row.tokens,
                                            capRequests = row.capRequests,
                                            capTokens = row.capTokens,
                                            solidRequests = row.solidRequests,
                                            lockedRequests = row.lockedRequests,
                                            solidTokens = row.solidTokens,
                                            lockedTokens = row.lockedTokens,
                                            exactCalls = row.exactCalls,
                                            exactTokens = row.exactTokens,
                                            exactCapRequests = row.exactCapRequests,
                                            exactCapTokens = row.exactCapTokens,
                                            exactSolidRequests = row.exactSolidRequests,
                                            exactLockedRequests = row.exactLockedRequests,
                                            exactSolidTokens = row.exactSolidTokens,
                                            exactLockedTokens = row.exactLockedTokens,
                                            remainingRequests = row.remainingRequests,
                                            restriction = row.restriction,
                                            overCapWithoutRestriction = row.overCapWithoutRestriction,
                                            retryableAfterLimit = row.retryableAfterLimit,
                                            isPreviousPeriod = period.isPrevious,
                                            showsUnusedHint = true,
                                            onClick = { selectedModel = row.upstreamModel },
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    selectedModel?.let { upstream ->
        val targetAccounts = remember(accounts, scopedId) {
            if (scopedId != null) accounts.filter { it.id == scopedId } else accounts
        }
        val detailStat = remember(
            upstream, targetAccounts, accounts, mergedCatalog, unsupportedAccountIds, accountLabels, accountTiers, usageMap, period, scopedId, now, quotaState,
        ) {
            runtime.quotas.buildRowStat(
                upstreamModel = upstream,
                targetAccounts = targetAccounts,
                allAccounts = accounts,
                catalog = mergedCatalog,
                unsupportedAccountIds = unsupportedAccountIds,
                accountLabels = accountLabels,
                accountTiers = accountTiers,
                usageByAccount = usageMap,
                period = period,
                scopedAccountId = scopedId,
                isSingleAccount = scopedId != null,
                now = now,
                current = quotaState,
            )
        }
        ModelQuotaDetailSheet(
            stat = detailStat,
            period = period,
            scopedAccountName = scopedAccount?.label,
            onDismiss = { selectedModel = null },
            onSelectAccount = { accId ->
                nav.quotaAccountId = accId
                selectedModel = null
            },
            onJumpToRecords = {
                selectedModel = null
                nav.openFilteredRecords(
                    range = if (period.isPrevious) HistoryRange.PREVIOUS_CYCLE else HistoryRange.CURRENT_CYCLE,
                    account = scopedId,
                    model = detailStat.upstreamModel,
                )
            },
        )
    }
}

@Composable
private fun QuotaScopeControls(
    poolCount: Int,
    selectableAccounts: List<Account>,
    scopedAccount: Account?,
    period: QuotaPeriod,
    onSelectAccount: (String?) -> Unit,
    onSelectPeriod: (QuotaPeriod) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    var menuOpen by remember { mutableStateOf(false) }

    Row(
        Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Box(Modifier.weight(1f)) {
            Surface(
                modifier = Modifier.fillMaxWidth().heightIn(min = 36.dp),
                shape = RoundedCornerShape(9.dp),
                color = colors.surface,
                border = BorderStroke(1.dp, colors.outlineVariant),
                onClick = { menuOpen = true },
            ) {
                Row(
                    Modifier.padding(horizontal = 10.dp, vertical = 7.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(Icons.Outlined.Person, contentDescription = null, modifier = Modifier.size(16.dp), tint = colors.onSurfaceVariant)
                    Text(
                        scopedAccount?.label ?: "全部账号",
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.onSurface,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (scopedAccount != null && scopedAccount.tier != AccountTier.UNKNOWN) {
                        Badge(scopedAccount.tier.label, tierColor(scopedAccount.tier))
                    } else if (scopedAccount == null) {
                        Text(
                            number(poolCount),
                            style = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum"),
                            color = colors.outline,
                        )
                    }
                    Spacer(Modifier.weight(1f))
                    Icon(Icons.Outlined.KeyboardArrowDown, contentDescription = null, modifier = Modifier.size(16.dp), tint = colors.outline)
                }
            }

            DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                DropdownMenuItem(
                    text = { Text("全部账号（${number(poolCount)}）") },
                    onClick = { menuOpen = false; onSelectAccount(null) },
                    trailingIcon = if (scopedAccount == null) ({ Icon(Icons.Outlined.Check, null, Modifier.size(16.dp)) }) else null,
                )
                if (selectableAccounts.isNotEmpty()) {
                    HorizontalDivider()
                    selectableAccounts.forEach { acc ->
                        val title = if (acc.tier == AccountTier.UNKNOWN) acc.label else "${acc.label} · ${acc.tier.label}"
                        DropdownMenuItem(
                            text = { Text(title) },
                            onClick = { menuOpen = false; onSelectAccount(acc.id) },
                            trailingIcon = if (scopedAccount?.id == acc.id) ({ Icon(Icons.Outlined.Check, null, Modifier.size(16.dp)) }) else null,
                        )
                    }
                }
            }
        }

        CompactSegmentedPill(
            options = QuotaPeriod.entries,
            selected = period,
            label = { it.label },
            onSelect = onSelectPeriod,
        )
    }
}

@Composable
internal fun <T> CompactSegmentedPill(
    options: List<T>,
    selected: T,
    label: (T) -> String,
    modifier: Modifier = Modifier,
    onSelect: (T) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Row(
        modifier = modifier
            .height(36.dp)
            .background(colors.surfaceVariant, RoundedCornerShape(9.dp))
            .padding(2.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        options.forEach { item ->
            val isSelected = item == selected
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(7.dp))
                    .background(if (isSelected) colors.surface else Color.Transparent)
                    .clickable(role = Role.RadioButton) { onSelect(item) }
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    label(item),
                    style = MaterialTheme.typography.labelMedium.copy(fontFeatureSettings = "tnum"),
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    color = colors.onSurface,
                    maxLines = 1,
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ModelQuotaDetailSheet(
    stat: ModelQuotaRowStat,
    period: QuotaPeriod,
    scopedAccountName: String?,
    onDismiss: () -> Unit,
    onSelectAccount: (String) -> Unit,
    onJumpToRecords: () -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val context = LocalContext.current
    val toast = LocalToast.current
    val colors = MaterialTheme.colorScheme

    val reqTone: Color? = when {
        stat.isRestricted -> if (stat.restriction == QuotaRestrictionKind.REQUESTS || stat.restriction == QuotaRestrictionKind.BOTH) colors.error else null
        stat.rawRequestRatio >= 0.8 || stat.effectiveRequestRatio >= 0.8 -> colors.tertiary
        else -> null
    }
    val tokTone: Color? = when {
        stat.isRestricted -> if (stat.restriction == QuotaRestrictionKind.TOKENS || stat.restriction == QuotaRestrictionKind.BOTH) colors.error else null
        stat.rawTokenRatio >= 0.8 || stat.effectiveTokenRatio >= 0.8 -> colors.tertiary
        else -> null
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.background,
    ) {
        Column(
            Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text("模型额度详情", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                TextButton(onClick = onDismiss) { Text("完成", fontWeight = FontWeight.SemiBold) }
            }

            GatewayCard {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.Top,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        Text(
                            stat.displayModel,
                            style = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                            fontWeight = FontWeight.SemiBold,
                        )
                        Text(
                            scopedAccountName ?: "全部 ${number(stat.perAccount.size)} 个账号合计",
                            style = MaterialTheme.typography.labelSmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                    IconButton(onClick = {
                        copyText(context, "模型 ID", stat.displayModel)
                        toast("已复制模型名")
                    }) {
                        Icon(BridgeIcons.Copy, "复制模型名", tint = colors.primary)
                    }
                }

                HorizontalDivider()

                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        if (period.isPrevious) "上一周期调用" else "可用余量",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                    when {
                        period.isPrevious -> Text(
                            "${number(stat.calls)} 次",
                            style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"),
                            fontWeight = FontWeight.SemiBold,
                            color = colors.onSurface,
                        )
                        stat.isRestricted -> Text(
                            "0 次",
                            style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"),
                            fontWeight = FontWeight.SemiBold,
                            color = colors.error,
                        )
                        stat.remainingRequests < 0 -> Text(
                            "未知",
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.SemiBold,
                            color = colors.onSurfaceVariant,
                        )
                        else -> Text(
                            "${number(stat.remainingRequests)} 次",
                            style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"),
                            fontWeight = FontWeight.SemiBold,
                            color = colors.onSurface,
                        )
                    }
                }

                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(11.dp),
                ) {
                    QuotaGaugeColumn(
                        label = "次数",
                        usedText = number(stat.calls),
                        capText = if (stat.capRequests < 0) "-" else number(stat.capRequests),
                        tone = reqTone,
                        solid = stat.exactSolidRequests,
                        locked = stat.exactLockedRequests,
                        cap = stat.exactCapRequests,
                        rawRatio = stat.rawRequestRatio,
                        isRestricted = stat.isRestricted,
                        isLarge = true,
                        modifier = Modifier.weight(1f),
                    )
                    Box(
                        Modifier
                            .width(0.5.dp)
                            .height(26.dp)
                            .background(colors.outlineVariant),
                    )
                    QuotaGaugeColumn(
                        label = "Token",
                        usedText = ModelQuotaFormatting.compactTokens(stat.tokens),
                        capText = if (stat.capTokens < 0L) "-" else ModelQuotaFormatting.compactTokens(stat.capTokens),
                        tone = tokTone,
                        solid = stat.exactSolidTokens,
                        locked = stat.exactLockedTokens,
                        cap = stat.exactCapTokens,
                        rawRatio = stat.rawTokenRatio,
                        isRestricted = stat.isRestricted,
                        isLarge = true,
                        modifier = Modifier.weight(1f),
                    )
                }
            }

            if (stat.perAccount.isNotEmpty()) {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(
                        Modifier.fillMaxWidth().padding(end = 24.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        SectionTitle("各账号明细 · ${number(stat.perAccount.size)}")
                        Text(
                            if (period.isPrevious) "调用次数" else "剩余次数",
                            style = MaterialTheme.typography.labelSmall,
                            color = colors.outline,
                        )
                    }

                    Surface(
                        modifier = Modifier.fillMaxWidth(),
                        shape = MaterialTheme.shapes.large,
                        color = colors.surface,
                        border = BorderStroke(1.dp, colors.outlineVariant),
                    ) {
                        Column(Modifier.fillMaxWidth()) {
                            stat.perAccount.forEachIndexed { idx, accStat ->
                                if (idx > 0) {
                                    HorizontalDivider(Modifier.padding(start = 13.dp), color = colors.outlineVariant)
                                }
                                QuotaDualRow(
                                    title = accStat.accountLabel,
                                    isModelTitle = false,
                                    tierBadge = accStat.accountTier,
                                    calls = accStat.calls,
                                    tokens = accStat.tokens,
                                    capRequests = accStat.capRequests,
                                    capTokens = accStat.capTokens,
                                    solidRequests = accStat.solidRequests,
                                    lockedRequests = accStat.lockedRequests,
                                    solidTokens = accStat.solidTokens,
                                    lockedTokens = accStat.lockedTokens,
                                    remainingRequests = accStat.remainingRequests,
                                    restriction = accStat.restriction,
                                    overCapWithoutRestriction = accStat.overCapWithoutRestriction,
                                    retryableAfterLimit = accStat.retryableAfterLimit,
                                    isPreviousPeriod = period.isPrevious,
                                    showsUnusedHint = true,
                                    onClick = { onSelectAccount(accStat.accountId) },
                                )
                            }
                        }
                    }
                }
            }

            FilledTonalButton(
                onClick = onJumpToRecords,
                modifier = Modifier.fillMaxWidth().heightIn(min = 44.dp),
                shape = RoundedCornerShape(12.dp),
                colors = ButtonDefaults.filledTonalButtonColors(
                    containerColor = colors.primaryContainer,
                    contentColor = colors.primary,
                ),
            ) {
                Icon(Icons.AutoMirrored.Outlined.List, contentDescription = null, modifier = Modifier.size(18.dp))
                Text(
                    if (period.isPrevious) "查看上一周期调用记录" else "查看本周期调用记录",
                    modifier = Modifier.padding(start = 6.dp),
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun QuotaSettingsScreen(
    runtime: BridgeRuntime,
    nav: BridgeNavigation,
    catalogAccounts: List<Account>,
) {
    val context = LocalContext.current
    val toast = LocalToast.current
    val clipboard = remember(context) { context.getSystemService(ClipboardManager::class.java) }
    val preferences by runtime.state.state.collectAsStateWithLifecycle()
    val quotaState by runtime.quotas.state.collectAsStateWithLifecycle()
    val colors = MaterialTheme.colorScheme

    var selectedTier by rememberSaveable { mutableStateOf(AccountTier.PRO) }
    var importPreview by remember { mutableStateOf<QuotaImportPreview?>(null) }
    var showResetConfirm by rememberSaveable { mutableStateOf(false) }

    val recentRecords = history(runtime, since = 0L)
    val allKnownModels = remember(catalogAccounts, recentRecords, preferences.accounts, quotaState) {
        val cat = Catalog.merge(catalogAccounts).entries.map { it.model.name }
        val hist = recentRecords.map { it.upstreamModel.ifBlank { it.model } }
        val configured = runtime.quotas.configuredUpstreamModels(quotaState)
        ModelQuotaStore.orderedUniqueUpstreamModels(cat + hist + configured, emptyMap(), preferences.accounts)
            .filterNot(Catalog::isExcludedAlias)
    }

    val heldTierSummary = remember(preferences.accounts) {
        val counts = preferences.accounts.filter { it.tier != AccountTier.UNKNOWN }.groupingBy { it.tier }.eachCount()
        val parts = listOf(AccountTier.ULTRA, AccountTier.ULTRA_TRIAL, AccountTier.PRO, AccountTier.PRO_TRIAL, AccountTier.FREE).mapNotNull { tier ->
            counts[tier]?.takeIf { it > 0 }?.let { "${tier.label} ×$it" }
        }
        if (parts.isEmpty()) null else "你的账号：${parts.joinToString(" · ")}"
    }

    val modCount = remember(selectedTier, allKnownModels, quotaState) {
        runtime.quotas.modifiedCount(selectedTier, allKnownModels, quotaState)
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        item {
            GatewayCard {
                DetailValue("数据来源", runtime.quotas.sourceLabelFor(quotaState))
                HorizontalDivider()
                Row(
                    Modifier
                        .fillMaxWidth()
                        .clickable(role = Role.Button) {
                            val raw = runCatching {
                                clipboard?.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()
                            }.getOrNull()
                            if (raw.isNullOrBlank()) {
                                toast("剪贴板为空")
                            } else {
                                runCatching { runtime.quotas.previewImport(raw, quotaState) }
                                    .onSuccess { importPreview = it }
                                    .onFailure { toast(it.message ?: "剪贴板内容不是有效的配额 JSON") }
                            }
                        }
                        .padding(vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(BridgeIcons.Import, contentDescription = null, modifier = Modifier.size(18.dp), tint = colors.primary)
                    Text("从剪贴板导入", color = colors.primary, fontWeight = FontWeight.Medium)
                }
                HorizontalDivider()
                Row(
                    Modifier
                        .fillMaxWidth()
                        .clickable(role = Role.Button) {
                            val json = runtime.quotas.exportJson(allKnownModels, quotaState)
                            copyText(context, "配额上限 JSON", json)
                            toast("已复制配额上限 JSON")
                        }
                        .padding(vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(BridgeIcons.Copy, contentDescription = null, modifier = Modifier.size(18.dp), tint = colors.primary)
                    Text("复制为 JSON", color = colors.primary, fontWeight = FontWeight.Medium)
                }
            }
        }

        item {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                    AccountTier.quotaTiers.forEachIndexed { idx, tier ->
                        SegmentedButton(
                            selected = selectedTier == tier,
                            onClick = { selectedTier = tier },
                            shape = SegmentedButtonDefaults.itemShape(idx, AccountTier.quotaTiers.size),
                        ) {
                            Text(tier.label)
                        }
                    }
                }
                heldTierSummary?.let {
                    Text(it, Modifier.padding(horizontal = 2.dp), style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
            }
        }

        item {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 2.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        "${selectedTier.label} · ${number(allKnownModels.size)} 个模型",
                        style = MaterialTheme.typography.labelLarge,
                        color = colors.onSurfaceVariant,
                    )
                    if (modCount > 0) {
                        Text(
                            "已修改 ${number(modCount)}",
                            style = MaterialTheme.typography.labelMedium,
                            color = colors.primary,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                }

                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.large,
                    color = colors.surface,
                    border = BorderStroke(1.dp, colors.outlineVariant),
                ) {
                    Column(Modifier.fillMaxWidth()) {
                        allKnownModels.forEachIndexed { idx, upstream ->
                            if (idx > 0) {
                                HorizontalDivider(Modifier.padding(start = 14.dp), color = colors.outlineVariant)
                            }
                            val display = Catalog.canonicalDisplayModel(upstream)
                            val cap = runtime.quotas.cap(upstream, selectedTier, quotaState)
                            val modified = runtime.quotas.isModified(upstream, selectedTier, quotaState)
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clickable { nav.open(Page.QuotaEdit(upstream, selectedTier)) }
                                    .padding(horizontal = 14.dp, vertical = 11.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        Text(
                                            display,
                                            style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
                                            fontWeight = FontWeight.SemiBold,
                                        )
                                        if (modified) {
                                            Box(Modifier.size(7.dp).background(colors.primary, CircleShape))
                                        }
                                    }
                                    Text(
                                        quotaCapSummaryText(cap),
                                        style = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum"),
                                        color = colors.onSurfaceVariant,
                                    )
                                }
                                Icon(
                                    Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                                    contentDescription = null,
                                    modifier = Modifier.size(18.dp),
                                    tint = colors.outline,
                                )
                            }
                        }
                    }
                }
            }
        }

        item {
            val canRestore = runtime.quotas.hasCustomizations(quotaState)
            GatewayCard {
                TextButton(
                    onClick = { showResetConfirm = true },
                    enabled = canRestore,
                    modifier = Modifier.fillMaxWidth(),
                    colors = ButtonDefaults.textButtonColors(contentColor = colors.error),
                ) {
                    Text("恢复全部默认")
                }
            }
        }
    }

    if (showResetConfirm) {
        AlertDialog(
            onDismissRequest = { showResetConfirm = false },
            title = { Text("恢复全部默认配额？") },
            text = { Text("导入和手动修改的上限都会被覆盖。") },
            dismissButton = { TextButton(onClick = { showResetConfirm = false }) { Text("取消") } },
            confirmButton = {
                TextButton(onClick = {
                    showResetConfirm = false
                    runCatching { runtime.quotas.restoreAllDefaults() }
                        .onSuccess { toast("已恢复全部默认配额") }
                        .onFailure(runtime::report)
                }) {
                    Text("恢复默认", color = colors.error)
                }
            },
        )
    }

    importPreview?.let { preview ->
        QuotaImportPreviewSheet(
            preview = preview,
            onDismiss = { importPreview = null },
            onApply = {
                runCatching { runtime.quotas.applyImport(preview) }
                    .onSuccess {
                        importPreview = null
                        toast("已更新 ${number(preview.changes.size)} 项配额上限")
                    }
                    .onFailure(runtime::report)
            },
        )
    }
}

private enum class QuotaEditMode(val label: String) {
    FIXED("固定上限"),
    UNKNOWN("未知"),
    UNAVAILABLE("不可用"),
}

private fun quotaCapSummaryText(cap: ModelQuotaCap): String {
    if (cap.isUnknown) return "未知"
    if (cap.isUnavailable) return "不可用"
    val req = if (cap.maxRequests < 0) "-" else number(cap.maxRequests)
    val tok = if (cap.maxTokens < 0L) "-" else number(cap.maxTokens)
    return "次数 $req · Token $tok"
}

private fun quotaDefaultFooterText(baseline: ModelQuotaCap): String {
    if (baseline.isUnknown) return "默认值：未知"
    if (baseline.isUnavailable) return "默认值：不可用"
    val req = if (baseline.maxRequests < 0) "未知" else "${number(baseline.maxRequests)} 次"
    val tok = if (baseline.maxTokens < 0L) "未知" else "${number(baseline.maxTokens)} Token"
    return "默认值：$req · $tok"
}

private fun parseFixedQuotaRequests(raw: String): Int? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty() || trimmed == "-") return -1
    if (!trimmed.all(Char::isDigit)) return null
    return trimmed.toIntOrNull()?.takeIf { it >= 0 }
}

private fun parseFixedQuotaTokens(raw: String): Long? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty() || trimmed == "-") return -1L
    if (!trimmed.all(Char::isDigit)) return null
    return trimmed.toLongOrNull()?.takeIf { it >= 0L }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun QuotaEditScreen(
    runtime: BridgeRuntime,
    nav: BridgeNavigation,
    page: Page.QuotaEdit,
) {
    val toast = LocalToast.current
    val focusManager = LocalFocusManager.current
    val quotaState by runtime.quotas.state.collectAsStateWithLifecycle()
    val display = Catalog.canonicalDisplayModel(page.upstreamModel)
    val current = runtime.quotas.cap(page.upstreamModel, page.tier, quotaState)
    val baseline = runtime.quotas.baselineCap(page.upstreamModel, page.tier, quotaState)

    fun initialModeFor(cap: ModelQuotaCap): QuotaEditMode = when {
        cap.isUnknown -> QuotaEditMode.UNKNOWN
        cap.isUnavailable -> QuotaEditMode.UNAVAILABLE
        else -> QuotaEditMode.FIXED
    }

    fun draftRequestsFor(cap: ModelQuotaCap, fallback: ModelQuotaCap): String = when {
        cap.isUnknown || cap.isUnavailable -> (if (fallback.maxRequests > 0) fallback.maxRequests else 100).toString()
        cap.maxRequests < 0 -> ""
        else -> cap.maxRequests.toString()
    }

    fun draftTokensFor(cap: ModelQuotaCap, fallback: ModelQuotaCap): String = when {
        cap.isUnknown || cap.isUnavailable -> (if (fallback.maxTokens > 0L) fallback.maxTokens else 10_000_000L).toString()
        cap.maxTokens < 0L -> ""
        else -> cap.maxTokens.toString()
    }

    var mode by rememberSaveable(page.upstreamModel, page.tier) {
        mutableStateOf(initialModeFor(current))
    }
    var requestsDraft by rememberSaveable(page.upstreamModel, page.tier) {
        mutableStateOf(draftRequestsFor(current, baseline))
    }
    var tokensDraft by rememberSaveable(page.upstreamModel, page.tier) {
        mutableStateOf(draftTokensFor(current, baseline))
    }

    val draftCap: ModelQuotaCap? = when (mode) {
        QuotaEditMode.UNKNOWN -> ModelQuotaCap.UNKNOWN
        QuotaEditMode.UNAVAILABLE -> ModelQuotaCap.UNAVAILABLE
        QuotaEditMode.FIXED -> {
            val r = parseFixedQuotaRequests(requestsDraft)
            val t = parseFixedQuotaTokens(tokensDraft)
            if (r != null && t != null && !(r < 0 && t < 0L) && !(r == 0 && t == 0L)) {
                ModelQuotaCap(maxRequests = r, maxTokens = t)
            } else {
                null
            }
        }
    }

    val canSave = draftCap != null && draftCap != current
    val differsFromBaseline = draftCap == null || draftCap != baseline

    fun saveAndClose() {
        focusManager.clearFocus()
        val next = draftCap ?: return
        val existing = runtime.quotas.cap(page.upstreamModel, page.tier)
        if (next != existing) {
            val result = runCatching { runtime.quotas.setCap(next, page.upstreamModel, page.tier) }
            if (result.isFailure) {
                runtime.report(result.exceptionOrNull()!!)
                return
            }
            toast("已保存")
        }
        nav.back()
    }

    SideEffect {
        nav.quotaEditCanSave = canSave
        nav.quotaEditSave = ::saveAndClose
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp)
            .imePadding(),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Row(
            Modifier.padding(horizontal = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                display,
                style = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                fontWeight = FontWeight.SemiBold,
            )
            Badge(page.tier.label, tierColor(page.tier))
        }

        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
            QuotaEditMode.entries.forEachIndexed { idx, candidate ->
                SegmentedButton(
                    selected = mode == candidate,
                    onClick = {
                        if (candidate != QuotaEditMode.FIXED) {
                            focusManager.clearFocus()
                        } else if (requestsDraft.isBlank() && tokensDraft.isBlank()) {
                            requestsDraft = (if (baseline.maxRequests > 0) baseline.maxRequests else 100).toString()
                            tokensDraft = (if (baseline.maxTokens > 0L) baseline.maxTokens else 10_000_000L).toString()
                        }
                        mode = candidate
                    },
                    shape = SegmentedButtonDefaults.itemShape(idx, QuotaEditMode.entries.size),
                ) {
                    Text(candidate.label)
                }
            }
        }

        if (mode == QuotaEditMode.FIXED) {
            val reqInvalid = parseFixedQuotaRequests(requestsDraft) == null
            val tokInvalid = parseFixedQuotaTokens(tokensDraft) == null
            GatewayCard {
                OutlinedTextField(
                    value = requestsDraft,
                    onValueChange = { requestsDraft = it.take(32) },
                    label = { Text("每日次数") },
                    placeholder = { Text("未知", modifier = Modifier.fillMaxWidth(), textAlign = TextAlign.End) },
                    isError = reqInvalid,
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                    textStyle = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum", textAlign = TextAlign.End),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Next),
                )
                OutlinedTextField(
                    value = tokensDraft,
                    onValueChange = { tokensDraft = it.take(32) },
                    label = { Text("每日 Token") },
                    placeholder = { Text("未知", modifier = Modifier.fillMaxWidth(), textAlign = TextAlign.End) },
                    isError = tokInvalid,
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                    textStyle = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum", textAlign = TextAlign.End),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { focusManager.clearFocus() }),
                )
            }
        }

        Text(
            quotaDefaultFooterText(baseline),
            modifier = Modifier.padding(horizontal = 2.dp),
            style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )

        if (differsFromBaseline) {
            GatewayCard {
                TextButton(
                    onClick = {
                        focusManager.clearFocus()
                        mode = initialModeFor(baseline)
                        requestsDraft = draftRequestsFor(baseline, baseline)
                        tokensDraft = draftTokensFor(baseline, baseline)
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("恢复默认")
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun QuotaImportPreviewSheet(
    preview: QuotaImportPreview,
    onDismiss: () -> Unit,
    onApply: () -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val colors = MaterialTheme.colorScheme

    val grouped = remember(preview.changes) {
        val map = linkedMapOf<String, Triple<AccountTier, String, MutableList<QuotaImportDiffItem>>>()
        for (item in preview.changes) {
            val k = "${item.tier.name}|${item.displayModel}"
            map.getOrPut(k) { Triple(item.tier, item.displayModel, mutableListOf()) }.third += item
        }
        map.values.toList()
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.background,
    ) {
        Column(
            Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                TextButton(onClick = onDismiss) { Text("取消") }
                Text("导入配额上限", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                TextButton(onClick = onApply, enabled = preview.changes.isNotEmpty()) {
                    Text("应用", fontWeight = FontWeight.SemiBold)
                }
            }

            if (preview.changes.isEmpty()) {
                Column(
                    Modifier.fillMaxWidth().padding(vertical = 28.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(Icons.Outlined.CheckCircle, null, Modifier.size(36.dp), tint = positive())
                    Text("已是最新", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    Text("剪贴板中的配额与当前配置一致。", style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
            } else {
                GatewayCard {
                    DetailValue("来源", "剪贴板")
                    HorizontalDivider()
                    DetailValue("变更", "${number(preview.changes.size)} 项", monospaced = true)
                }

                SectionTitle("将要更新")
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.large,
                    color = colors.surface,
                    border = BorderStroke(1.dp, colors.outlineVariant),
                ) {
                    Column(Modifier.fillMaxWidth()) {
                        grouped.forEachIndexed { idx, (tier, displayModel, diffs) ->
                            if (idx > 0) {
                                HorizontalDivider(Modifier.padding(start = 14.dp), color = colors.outlineVariant)
                            }
                            Column(
                                Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                                verticalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                Row(
                                    Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Text(
                                        displayModel,
                                        style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
                                        fontWeight = FontWeight.SemiBold,
                                    )
                                    Badge(tier.label, tierColor(tier))
                                }
                                diffs.forEach { diff ->
                                    Row(
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        val s = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum")
                                        Text(diff.metricLabel, style = s, color = colors.onSurfaceVariant)
                                        Text(if (diff.oldValue < 0L) "未知" else number(diff.oldValue), style = s, color = colors.onSurfaceVariant)
                                        Text("→", style = s, color = colors.outline)
                                        Text(
                                            if (diff.newValue < 0L) "未知" else number(diff.newValue),
                                            style = s,
                                            fontWeight = FontWeight.SemiBold,
                                            color = colors.primary,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
