package com.carpe.ideashell.ui.assistant

import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.carpe.ideashell.IdeashellApp
import com.carpe.ideashell.ui.theme.ApplyEdgeToEdge
import com.carpe.ideashell.ui.theme.IdeashellTheme
import com.carpe.ideashell.ui.theme.isDark

/**
 * 拾忆自己的 AI 对话窗口：独立的应用窗口（自己的任务，最近任务里是单独的一张卡），不依赖闪念贝壳。
 * 语音回执卡片上的「放大」把问答带进来（[EXTRA_TURNS]：问、答、问、答……）。
 */
class AssistantChatActivity : ComponentActivity() {

    private val viewModel: AssistantChatViewModel by viewModels { AssistantChatViewModel.Factory }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val container = (application as IdeashellApp).container
        if (savedInstanceState == null) viewModel.seed(intent.getStringArrayListExtra(EXTRA_TURNS).orEmpty())
        setContent {
            val settings by container.settings.state.collectAsStateWithLifecycle()
            IdeashellTheme(settings.themeMode) {
                ApplyEdgeToEdge(isDark(settings.themeMode))
                AssistantChatScreen(viewModel = viewModel, onClose = { finish() })
            }
        }
    }

    companion object {
        const val EXTRA_TURNS = "turns"

        /** 从悬浮窗（Service）拉起：新任务里的独立窗口 */
        fun intent(context: Context, turns: List<String> = emptyList()): Intent =
            Intent(context, AssistantChatActivity::class.java)
                .putStringArrayListExtra(EXTRA_TURNS, ArrayList(turns))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
    }
}
