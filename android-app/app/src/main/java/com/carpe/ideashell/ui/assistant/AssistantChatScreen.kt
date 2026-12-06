package com.carpe.ideashell.ui.assistant

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.carpe.ideashell.R
import com.carpe.ideashell.ui.theme.Brand

private val STARTERS = listOf("今天还有什么没做？", "明天天气怎么样", "我这周做了哪些事", "家里有哪些灯开着")

@Composable
fun AssistantChatScreen(viewModel: AssistantChatViewModel, onClose: () -> Unit) {
    val msgs by viewModel.msgs.collectAsStateWithLifecycle()
    val busy by viewModel.busy.collectAsStateWithLifecycle()
    val scheme = MaterialTheme.colorScheme
    val listState = rememberLazyListState()
    var input by rememberSaveable { mutableStateOf("") }

    // 新内容（含流式增长）出来就滚到底
    val tail = msgs.lastOrNull()
    LaunchedEffect(msgs.size, tail?.text?.length, tail?.status) {
        if (msgs.isNotEmpty()) listState.scrollToItem(msgs.lastIndex)
    }

    val send = {
        val t = input.trim()
        if (t.isNotEmpty() && !busy) {
            viewModel.send(t)
            input = ""
        }
    }

    Column(
        Modifier
            .fillMaxSize()
            .background(scheme.background)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding(),
    ) {
        // 标题栏
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconBtn(onClose) { Icon(Icons.Filled.Close, "关闭", tint = scheme.onSurface) }
            Text(
                "AI 对话", Modifier.weight(1f).padding(start = 4.dp),
                style = MaterialTheme.typography.titleLarge, color = scheme.onSurface,
            )
            if (msgs.isNotEmpty()) IconBtn({ viewModel.clear() }) { Icon(Icons.Filled.Refresh, "新对话", tint = scheme.onSurfaceVariant) }
        }

        Box(Modifier.weight(1f).fillMaxWidth()) {
            if (msgs.isEmpty()) {
                Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("问我点什么", style = MaterialTheme.typography.titleMedium, color = scheme.onSurface)
                    Spacer(Modifier.height(4.dp))
                    Text(
                        "能查你的待办和笔记、联网搜索、控制手机和家里的设备",
                        style = MaterialTheme.typography.bodyMedium, color = scheme.onSurfaceVariant,
                    )
                    Spacer(Modifier.height(16.dp))
                    STARTERS.forEach { s -> Chip(s) { viewModel.send(s) } }
                }
            } else {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 14.dp, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    items(msgs, key = { it.id }) { m ->
                        Bubble(m, isLast = m === msgs.last() && !busy, onSuggest = { viewModel.send(it) })
                    }
                }
            }
        }

        // 输入栏
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(
                Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(24.dp))
                    .background(scheme.surfaceContainerLowest)
                    .padding(horizontal = 16.dp, vertical = 12.dp),
            ) {
                if (input.isEmpty()) Text("问点什么…", color = scheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge)
                BasicTextField(
                    value = input,
                    onValueChange = { input = it },
                    modifier = Modifier.fillMaxWidth(),
                    textStyle = MaterialTheme.typography.bodyLarge.copy(color = scheme.onSurface),
                    cursorBrush = SolidColor(scheme.primary),
                    maxLines = 5,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                    keyboardActions = KeyboardActions(onSend = { send() }),
                )
            }
            val canSend = input.isNotBlank() && !busy
            Box(
                Modifier
                    .size(46.dp)
                    .clip(CircleShape)
                    .background(if (busy || canSend) Brand.Orange else scheme.surfaceContainerHigh)
                    .clickable(enabled = busy || canSend) { if (busy) viewModel.stop() else send() },
                contentAlignment = Alignment.Center,
            ) {
                if (busy) {
                    Box(Modifier.size(14.dp).clip(RoundedCornerShape(3.dp)).background(Brand.Brown))
                } else {
                    Icon(painterResource(R.drawable.ic_send_up), "发送", tint = if (canSend) Brand.Brown else scheme.onSurfaceVariant, modifier = Modifier.size(22.dp))
                }
            }
        }
    }
}

@Composable
private fun IconBtn(onClick: () -> Unit, content: @Composable () -> Unit) {
    Box(Modifier.size(44.dp).clip(CircleShape).clickable(onClick = onClick), contentAlignment = Alignment.Center) { content() }
}

@Composable
private fun Chip(text: String, onClick: () -> Unit) {
    Box(
        Modifier
            .padding(vertical = 4.dp)
            .clip(RoundedCornerShape(20.dp))
            .background(MaterialTheme.colorScheme.surfaceContainerLowest)
            .clickable(onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 10.dp),
    ) { Text(text, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurface) }
}

@Composable
private fun Bubble(m: ChatMsg, isLast: Boolean, onSuggest: (String) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    if (m.fromUser) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            Box(
                Modifier
                    .widthIn(max = 300.dp)
                    .clip(RoundedCornerShape(20.dp, 20.dp, 6.dp, 20.dp))
                    .background(Brand.OrangeSoft)
                    .padding(horizontal = 14.dp, vertical = 10.dp),
            ) {
                SelectionContainer { Text(m.text, style = MaterialTheme.typography.bodyLarge, color = Brand.Brown) }
            }
        }
        return
    }
    val uri = LocalUriHandler.current
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.Start) {
        Column(
            Modifier
                .widthIn(max = 340.dp)
                .clip(RoundedCornerShape(20.dp, 20.dp, 20.dp, 6.dp))
                .background(if (m.error) scheme.errorContainer else scheme.surfaceContainerLowest)
                .padding(horizontal = 14.dp, vertical = 10.dp),
        ) {
            if (m.text.isNotBlank()) {
                SelectionContainer {
                    Text(
                        m.text, style = MaterialTheme.typography.bodyLarge,
                        color = if (m.error) scheme.onErrorContainer else scheme.onSurface,
                    )
                }
            }
            if (m.streaming && m.status.isNotBlank()) {
                Text(m.status, style = MaterialTheme.typography.bodySmall, color = scheme.onSurfaceVariant, modifier = Modifier.padding(top = if (m.text.isBlank()) 0.dp else 6.dp))
            }
            if (m.actions.isNotEmpty() && !m.streaming) {
                Text("已执行 ${m.actions.size} 项操作", style = MaterialTheme.typography.labelSmall, color = scheme.onSurfaceVariant, modifier = Modifier.padding(top = 6.dp))
            }
        }
        if (m.sources.isNotEmpty() && !m.streaming) {
            Column(Modifier.padding(start = 6.dp, top = 4.dp)) {
                m.sources.take(4).forEach { h ->
                    Text(
                        "· " + h.title,
                        style = MaterialTheme.typography.labelSmall, color = scheme.primary,
                        maxLines = 1, overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.widthIn(max = 320.dp).clickable { h.url?.let { runCatching { uri.openUri(it) } } }.padding(vertical = 2.dp),
                    )
                }
            }
        }
        if (isLast && m.suggest.isNotEmpty()) {
            Column(Modifier.padding(top = 6.dp)) {
                m.suggest.forEach { s -> Chip(s) { onSuggest(s) } }
            }
        }
    }
}
