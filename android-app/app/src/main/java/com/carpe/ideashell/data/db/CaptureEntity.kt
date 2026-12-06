package com.carpe.ideashell.data.db

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.PrimaryKey

enum class CaptureStatus { PENDING, SENDING, DONE, FAILED }

/**
 * 离线队列里的一条记录。保存时只写入这一行（毫秒级，永不因网络失败），
 * 之后由后台同步到闪念贝壳 / 滴答。tags 以换行分隔存储。
 */
@Entity(tableName = "captures")
data class CaptureEntity(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    /** CaptureKind 的名字：TODO / DAILY / NOTE */
    val kind: String,
    /** 笔记标题；Daily Note / 待办为 null */
    val noteTitle: String?,
    /** 笔记正文 / Daily Note 条目正文 / 待办标题 */
    val body: String,
    val todoDate: String?,
    val todoTime: String?,
    val important: Boolean,
    val tags: String,
    val folderName: String?,
    /** 列表里展示的标题 */
    val summary: String,
    /** 列表里展示的副标题（类型 · 时间 / 标签 …） */
    val detail: String,
    /** 来源：app / quick / share / selection */
    val origin: String,
    val createdAt: Long,
    /** 最早可同步时间（给「撤销」留出缓冲；重试时用作下次尝试时间） */
    val readyAt: Long,
    val status: String = CaptureStatus.PENDING.name,
    val attempts: Int = 0,
    /** 同步成功后的说明（存到了哪里） */
    val resultText: String? = null,
    val lastError: String? = null,
    val updatedAt: Long = createdAt,
    /** 随笔记一起上传的图片（本地文件路径，换行分隔）；同步成功后文件会被删除 */
    @ColumnInfo(defaultValue = "") val images: String = "",
    /** 待办优先级：0 无 / 1 低 / 3 中 / 5 高（旧记录只有 [important]，等同于高） */
    @ColumnInfo(defaultValue = "0") val priority: Int = 0,
    /** 待办的重复规则（滴答 repeatFlag，如 `RRULE:FREQ=DAILY;INTERVAL=1`）；不重复为 null */
    val repeatRule: String? = null,
    /** 笔记：同步时追加到上一篇快记笔记的末尾，而不是新建（上一篇不在了就新建） */
    @ColumnInfo(defaultValue = "0") val appendToLast: Boolean = false,
    /** 待办：写进滴答任务「备注」的内容（取件码、屏幕上读到的细节等）；没有备注为空串 */
    @ColumnInfo(defaultValue = "") val todoNote: String = "",
)

/** 实际写给滴答的优先级 */
fun CaptureEntity.effectivePriority(): Int = if (priority > 0) priority else if (important) 5 else 0

fun CaptureEntity.tagList(): List<String> = if (tags.isEmpty()) emptyList() else tags.split('\n')

fun CaptureEntity.imageList(): List<String> = if (images.isEmpty()) emptyList() else images.split('\n')
