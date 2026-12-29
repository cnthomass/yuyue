package app.yuyue.me

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.yuyue.design.Icons
import app.yuyue.design.YY
import app.yuyue.design.YYField
import app.yuyue.design.YYGroup
import app.yuyue.design.YYLabel
import app.yuyue.design.YYNote
import app.yuyue.design.YYSegments
import app.yuyue.shelf.Field
import app.yuyue.speech.CloudVoice
import app.yuyue.t

/** Custom voice IDs for OpenAI-compatible Local / Custom TTS endpoints. */
@Composable
internal fun LocalCustomVoicesCard(
    p: CloudVoice.Provider,
    externalTick: Int = 0,
    onChanged: () -> Unit,
) {
    var voiceIdInput by remember { mutableStateOf("") }
    var nameInput by remember { mutableStateOf("") }
    var langInput by remember { mutableStateOf("") }
    var listVersion by remember { mutableIntStateOf(0) }
    val saved = remember(p, listVersion, externalTick) { CloudVoice.customLocalVoices(p) }

    fun submit() {
        val cleanId = voiceIdInput.trim()
        if (cleanId.isEmpty()) return
        CloudVoice.saveCustomLocalVoice(p, cleanId, nameInput, langInput)
        voiceIdInput = ""
        nameInput = ""
        langInput = ""
        listVersion++
        onChanged()
    }

    Spacer(Modifier.height(YY.s(12)))
    YYLabel(t("自定义音色"))
    YYGroup {
        row { YYField(t("音色 ID"), 58f) { Field(voiceIdInput, t("音色 ID")) { voiceIdInput = it } } }
        row { YYField(t("名称"), 58f) { Field(nameInput, t("显示名称（可选）")) { nameInput = it } } }
        row { YYField(t("语种"), 58f) { Field(langInput, t("语种（留空表示多语言，如 ja / fr）")) { langInput = it } } }
        row {
            val ready = voiceIdInput.trim().isNotEmpty()
            Row(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = YY.s(38))
                    .clickable(enabled = ready) { submit() }
                    .alpha(if (ready) 1f else 0.55f),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(YY.s(8)),
            ) {
                Icon(Icons.add, null, tint = YY.c.ok, modifier = Modifier.size(YY.s(14)))
                Text(t("添加音色"), style = YY.font(11.5f), color = YY.c.ok, modifier = Modifier.weight(1f))
            }
        }
        saved.forEach { v ->
            row {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .heightIn(min = YY.s(42))
                        .padding(vertical = YY.s(4)),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(YY.s(8)),
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(v.name, style = YY.font(11.5f), color = YY.c.t1, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        val detail = listOfNotNull(v.id, v.lang.takeIf { it.isNotEmpty() }).joinToString(" · ")
                        Text(
                            detail,
                            style = YY.font(10f).copy(fontFamily = FontFamily.Monospace),
                            color = YY.c.t3,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    Icon(
                        Icons.xmarkCircleFill,
                        contentDescription = t("移除"),
                        tint = YY.c.t3,
                        modifier = Modifier
                            .size(YY.s(16))
                            .clickable {
                                CloudVoice.removeCustomLocalVoice(p, v.id)
                                listVersion++
                                onChanged()
                            },
                    )
                }
            }
        }
    }
}

/** Collapsible advanced request parameters for OpenAI-compatible Local / Custom TTS endpoints. */
@Composable
internal fun LocalAdvancedParamsCard(
    p: CloudVoice.Provider,
    onChanged: () -> Unit,
) {
    val initial = remember(p) { CloudVoice.localAdvancedParams(p) }
    var expanded by remember(p) { mutableStateOf(false) }
    var responseFormat by remember(p) { mutableStateOf(initial.responseFormat) }
    var languageMode by remember(p) { mutableStateOf(initial.languageMode) }
    var languageCustom by remember(p) { mutableStateOf(initial.languageCustom) }
    var instructions by remember(p) { mutableStateOf(initial.instructions) }
    var extraBody by remember(p) { mutableStateOf(initial.extraBody) }
    var customHeaders by remember(p) { mutableStateOf(initial.customHeaders) }

    val extraBodyValid = remember(extraBody) { CloudVoice.parseOptionalJsonObject(extraBody).isSuccess }
    val customHeadersValid = remember(customHeaders) { CloudVoice.parseOptionalJsonObject(customHeaders).isSuccess }

    fun persist(
        fmt: String = responseFormat,
        langMode: String = languageMode,
        langCustom: String = languageCustom,
        inst: String = instructions,
        extra: String = extraBody,
        headers: String = customHeaders,
    ) {
        CloudVoice.saveLocalAdvancedParams(
            p,
            CloudVoice.LocalTtsAdvancedParams(
                responseFormat = fmt,
                languageMode = langMode,
                languageCustom = langCustom,
                instructions = inst,
                extraBody = if (CloudVoice.parseOptionalJsonObject(extra).isSuccess) extra else initial.extraBody,
                customHeaders = if (CloudVoice.parseOptionalJsonObject(headers).isSuccess) headers else initial.customHeaders,
            ),
        )
        onChanged()
    }

    Spacer(Modifier.height(YY.s(12)))
    YYGroup {
        row {
            Row(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = YY.s(40))
                    .clickable { expanded = !expanded },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(YY.s(8)),
            ) {
                Text(t("高级参数"), style = YY.font(11.5f, FontWeight.Medium), color = YY.c.t1, modifier = Modifier.weight(1f))
                Icon(
                    if (expanded) Icons.chevronUp else Icons.chevronDown,
                    null,
                    tint = YY.c.t3,
                    modifier = Modifier.size(YY.s(12)),
                )
            }
        }
    }

    AnimatedVisibility(visible = expanded) {
        Column(Modifier.fillMaxWidth().padding(top = YY.s(8)), verticalArrangement = Arrangement.spacedBy(YY.s(8))) {
            YYGroup {
                row {
                    Column(
                        Modifier.fillMaxWidth().padding(vertical = YY.s(8)),
                        verticalArrangement = Arrangement.spacedBy(YY.s(6)),
                    ) {
                        Text(t("返回音频格式"), style = YY.font(11.5f), color = YY.c.t1)
                        YYSegments(
                            listOf(
                                "auto" to t("自动"),
                                "mp3" to "MP3",
                                "wav" to "WAV",
                                "opus" to "Opus",
                                "aac" to "AAC",
                            ),
                            responseFormat,
                            { next ->
                                responseFormat = next
                                persist(fmt = next)
                            },
                            small = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                }
                row {
                    Column(
                        Modifier.fillMaxWidth().padding(vertical = YY.s(8)),
                        verticalArrangement = Arrangement.spacedBy(YY.s(6)),
                    ) {
                        Text(t("请求语言参数"), style = YY.font(11.5f), color = YY.c.t1)
                        YYSegments(
                            listOf(
                                "off" to t("不发送"),
                                "auto" to t("跟随当前书籍"),
                                "custom" to t("自定义"),
                            ),
                            languageMode,
                            { next ->
                                languageMode = next
                                persist(langMode = next)
                            },
                            small = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                }
                if (languageMode == "custom") {
                    row {
                        YYField(t("语种"), 58f) {
                            Field(languageCustom, "zh / en / ja") { next ->
                                languageCustom = next
                                persist(langCustom = next)
                            }
                        }
                    }
                }
                row {
                    YYField(t("朗读指令"), 68f) {
                        Field(instructions, t("默认朗读指令（可选）")) { next ->
                            instructions = next
                            persist(inst = next)
                        }
                    }
                }
                row {
                    YYField(t("附加参数"), 68f) {
                        Field(extraBody, t("附加 JSON 参数（可选）")) { next ->
                            extraBody = next
                            if (CloudVoice.parseOptionalJsonObject(next).isSuccess) {
                                persist(extra = next)
                            }
                        }
                    }
                }
                row {
                    YYField(t("请求头"), 68f) {
                        Field(customHeaders, t("自定义请求头（JSON，可选）")) { next ->
                            customHeaders = next
                            if (CloudVoice.parseOptionalJsonObject(next).isSuccess) {
                                persist(headers = next)
                            }
                        }
                    }
                }
            }
            if (!extraBodyValid || !customHeadersValid) {
                Text(
                    t("附加 JSON 参数格式有误，需为 JSON 对象"),
                    style = YY.font(10.5f),
                    color = YY.c.danger,
                    modifier = Modifier.padding(horizontal = YY.s(4)),
                )
            }
            YYNote(t("修改参数后将自动跳过旧缓存重新合成。"))
        }
    }
}
