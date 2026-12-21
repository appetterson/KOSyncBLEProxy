package net.kosyncbleproxy.app

import android.content.Context
import androidx.room.Dao
import androidx.room.Database
import androidx.room.Entity
import androidx.room.Insert
import androidx.room.PrimaryKey
import androidx.room.Query
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.Upsert
import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase
import kotlinx.coroutines.flow.Flow
import net.kosyncbleproxy.core.Access
import net.kosyncbleproxy.core.Baseline
import net.kosyncbleproxy.core.BaselineStore
import net.kosyncbleproxy.core.Progress
import net.kosyncbleproxy.core.ProgressUpdate
import net.kosyncbleproxy.core.QueueStore
import net.kosyncbleproxy.core.QueuedPut
import net.kosyncbleproxy.core.ReaderRegistry

@Entity(tableName = "queued_put")
data class QueuedPutEntity(
    @PrimaryKey val document: String,
    val progress: String,
    val percentage: Double,
    val device: String,
    val deviceId: String,
    val queuedAt: Long,
)

@Entity(tableName = "baseline")
data class BaselineEntity(
    @PrimaryKey val document: String,
    /** False: the server had no progress. */
    val known: Boolean,
    val progress: String?,
    val percentage: Double?,
    val device: String?,
    val deviceId: String?,
    val timestamp: Long?,
)

@Entity(tableName = "reader")
data class ReaderEntity(
    @PrimaryKey val address: String,
    val device: String,
    val deviceId: String,
    /** An [Access] name. */
    val access: String,
    val lastSeen: Long,
)

@Entity(tableName = "log")
data class LogEntity(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val time: Long,
    val reader: String?,
    val op: String,
    val document: String?,
    val outcome: String,
    val detail: String?,
    /** As the reader sent it; [ProxyDao.observeLog] fills it in from [BookEntity] when null. */
    val title: String?,
    val percentage: Double?,
    /** Why the reader asked, as it sent it (protocol.md §3.3). */
    val reason: String?,
)

/** Last title a reader sent for a document key, so every log line for it can show the book. */
@Entity(tableName = "book")
data class BookEntity(
    @PrimaryKey val document: String,
    val title: String,
)

@Dao
interface ProxyDao {
    @Upsert suspend fun upsertQueued(e: QueuedPutEntity)
    @Query("SELECT * FROM queued_put WHERE document = :d") suspend fun queued(d: String): QueuedPutEntity?
    @Query("SELECT * FROM queued_put ORDER BY queuedAt") suspend fun allQueued(): List<QueuedPutEntity>
    @Query("SELECT * FROM queued_put ORDER BY queuedAt") fun observeQueued(): Flow<List<QueuedPutEntity>>
    @Query("DELETE FROM queued_put WHERE document = :d AND queuedAt = :t AND progress = :p")
    suspend fun removeQueued(d: String, t: Long, p: String)
    @Query("DELETE FROM queued_put") suspend fun clearQueue()

    @Upsert suspend fun upsertBaseline(e: BaselineEntity)
    @Query("SELECT * FROM baseline WHERE document = :d") suspend fun baseline(d: String): BaselineEntity?

    @Upsert suspend fun upsertReader(e: ReaderEntity)
    @Query("SELECT * FROM reader WHERE address = :a") suspend fun reader(a: String): ReaderEntity?
    @Query("SELECT * FROM reader ORDER BY lastSeen DESC") fun observeReaders(): Flow<List<ReaderEntity>>
    @Query("UPDATE reader SET access = :access WHERE address = :a") suspend fun setAccess(a: String, access: String)
    @Query("DELETE FROM reader WHERE address = :a") suspend fun deleteReader(a: String)

    @Insert suspend fun insertLog(e: LogEntity)
    @Query("DELETE FROM log WHERE id <= (SELECT MAX(id) FROM log) - :keep") suspend fun pruneLog(keep: Int)
    @Upsert suspend fun upsertBook(e: BookEntity)
    @Query(
        """SELECT l.id, l.time, l.reader, l.op, l.document, l.outcome, l.detail, l.percentage, l.reason,
                  COALESCE(l.title, b.title) AS title
           FROM log l LEFT JOIN book b ON b.document = l.document
           ORDER BY l.id DESC LIMIT :limit""",
    )
    fun observeLog(limit: Int): Flow<List<LogEntity>>
    @Query("DELETE FROM log") suspend fun clearLog()
}

@Database(
    entities = [QueuedPutEntity::class, BaselineEntity::class, ReaderEntity::class, LogEntity::class, BookEntity::class],
    version = 3,
    exportSchema = false,
)
abstract class AppDb : RoomDatabase() {
    abstract fun dao(): ProxyDao

    companion object {
        private val MIGRATION_1_2 = object : Migration(1, 2) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE log ADD COLUMN title TEXT")
                db.execSQL("ALTER TABLE log ADD COLUMN percentage REAL")
                db.execSQL("CREATE TABLE IF NOT EXISTS book (document TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY(document))")
                db.execSQL("DELETE FROM log WHERE op = 'hello' AND outcome = 'ok'")
            }
        }

        private val MIGRATION_2_3 = object : Migration(2, 3) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE log ADD COLUMN reason TEXT")
            }
        }

        fun open(context: Context): AppDb = Room.databaseBuilder(context, AppDb::class.java, "proxy.db")
            .addMigrations(MIGRATION_1_2, MIGRATION_2_3)
            .build()
    }
}

class RoomQueueStore(private val dao: ProxyDao) : QueueStore {
    override suspend fun put(entry: QueuedPut) = with(entry.update) {
        dao.upsertQueued(QueuedPutEntity(document, progress, percentage, device, deviceId, entry.queuedAt))
    }
    override suspend fun get(document: String) = dao.queued(document)?.toModel()
    override suspend fun all() = dao.allQueued().map { it.toModel() }
    override suspend fun remove(entry: QueuedPut) =
        dao.removeQueued(entry.update.document, entry.queuedAt, entry.update.progress)

    private fun QueuedPutEntity.toModel() =
        QueuedPut(ProgressUpdate(document, progress, percentage, device, deviceId), queuedAt)
}

class RoomBaselineStore(private val dao: ProxyDao) : BaselineStore {
    override suspend fun get(document: String): Baseline? = dao.baseline(document)?.let { e ->
        if (!e.known) Baseline.None
        else Baseline.Known(
            Progress(e.document, e.progress.orEmpty(), e.percentage ?: 0.0, e.device.orEmpty(), e.deviceId.orEmpty(), e.timestamp),
        )
    }

    override suspend fun set(document: String, baseline: Baseline) = dao.upsertBaseline(
        when (baseline) {
            Baseline.None -> BaselineEntity(document, false, null, null, null, null, null)
            is Baseline.Known -> with(baseline.progress) {
                BaselineEntity(document, true, progress, percentage, device, deviceId, timestamp)
            }
        },
    )
}

class RoomReaderRegistry(
    private val dao: ProxyDao,
    private val askUser: (address: String, device: String) -> Unit,
) : ReaderRegistry {
    override suspend fun onHello(address: String, device: String, deviceId: String): Access {
        val existing = dao.reader(address)
        val access = existing?.let { Access.valueOf(it.access) } ?: Access.PENDING
        dao.upsertReader(ReaderEntity(address, device, deviceId, access.name, System.currentTimeMillis()))
        if (access == Access.PENDING) askUser(address, device)
        return access
    }

    override suspend fun isAllowed(address: String) = dao.reader(address)?.access == Access.ALLOWED.name
}
