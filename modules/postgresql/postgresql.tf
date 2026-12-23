resource "helm_release" "postgresql" {
  name       = "postgresql"
  namespace  = "data"
  repository = "https://charts.bitnami.com/bitnami"
  chart      = "postgresql"
  version    = "18.8.16"

  atomic  = true
  wait    = true
  timeout = 900

  values = [yamlencode({
    architecture = "standalone"
    # pgaudit chart varsayılanı; pg_stat_statements hangi sorgunun pahalı olduğunu gösterir (değişikliği yeniden başlatma ister).
    # Görünümü okumak için ilgili veritabanında bir kez: create extension if not exists pg_stat_statements;
    postgresqlSharedPreloadLibraries = "pgaudit,pg_stat_statements"
    auth = {
      username       = var.username
      database       = var.database
      existingSecret = "postgresql-auth"
      secretKeys = {
        adminPasswordKey = "postgres-password"
        userPasswordKey  = "password"
      }
      usePasswordFiles = true
    }
    primary = {
      priorityClassName = "talay-platform-critical"
      persistence = {
        enabled      = true
        storageClass = var.storage_class
        size         = var.storage_size
        annotations  = { "helm.sh/resource-policy" = "keep" }
      }
      resources = {
        requests = { cpu = "50m", memory = "1Gi" }
        # Sınır dosya önbelleğini de kapsar: 1 Gi iken 25 GB'lık veriler aynı sayfaları diskten yeniden okuyordu (2026-12-22).
        limits = { memory = "2Gi" }
      }
      extendedConfiguration = <<-EOT
        shared_buffers = 512MB
        effective_cache_size = 1536MB
        work_mem = 8MB
        maintenance_work_mem = 128MB
        # daha seyrek checkpoint: aynı sayfa kısa aralıklarla yeniden yazılmaz, WAL'a tam sayfa kopyası daha az girer
        checkpoint_timeout = 15min
        max_wal_size = 2GB
        wal_compression = lz4
        # SSD: rastgele okuma sıralı okumaya yakın
        random_page_cost = 1.1
        track_io_timing = on
      EOT
      pdb                   = { create = false }
      # exec pg_isready her çağrıda runc exec + Postgres backend fork'u demek; düşük CPU'da probe'un kendisi yük
      # oluyordu. TCP kontrolü kubelet içinden yapılır, container'da süreç başlatmaz.
      customLivenessProbe = {
        tcpSocket           = { port = "tcp-postgresql" }
        initialDelaySeconds = 30
        periodSeconds       = 30
        timeoutSeconds      = 10
        failureThreshold    = 6
      }
      customReadinessProbe = {
        tcpSocket        = { port = "tcp-postgresql" }
        periodSeconds    = 15
        timeoutSeconds   = 10
        failureThreshold = 6
      }
    }
    backup = {
      enabled = var.backup_enabled
      cronjob = {
        schedule          = "0 2 * * *"
        concurrencyPolicy = "Forbid"
        # Saklama: en çok 7 günlük yedek (uygulamaların gizlilik metinleri "yedekler 7 gün" der). Döküm zstd ile
        # sıkıştırılır; yarım kalan döküm .part adıyla kalır, tamamlanınca yeniden adlandırılır. Geri yükleme:
        #   zstd -dc pg_dumpall-<tarih>.pgdump.zst | psql -U postgres -f -
        command = [
          "/bin/bash",
          "-c",
          join("\n", [
            "set -euo pipefail",
            "export PGPASSWORD=\"$${PGPASSWORD:-$(< \"$PGPASSWORD_FILE\")}\"",
            "f=\"$${PGDUMP_DIR}/pg_dumpall-$(date '+%Y-%m-%d-%H-%M').pgdump.zst\"",
            "pg_dumpall --clean --if-exists --load-via-partition-root --quote-all-identifiers --no-password | zstd -q -3 -T1 -o \"$f.part\"",
            "mv \"$f.part\" \"$f\"",
            "find \"$PGDUMP_DIR\" -maxdepth 1 -name 'pg_dumpall-*' -mtime +6 -print -delete",
          ]),
        ]
        # Chart varsayılanı (nano, 192Mi) 2026-12-23'te yetmedi: pg_dump + zstd OOM ile öldü, o gece yedek alınamadı.
        resources = {
          requests = { cpu = "100m", memory = "192Mi" }
          limits   = { memory = "512Mi" }
        }
        storage = {
          enabled        = true
          storageClass   = var.storage_class
          size           = var.backup_size
          resourcePolicy = "keep"
        }
      }
    }
    metrics = {
      enabled = true
      resources = {
        requests = { cpu = "10m", memory = "48Mi" }
        limits   = { memory = "128Mi" }
      }
      service = {
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9187"
        }
      }
      serviceMonitor = { enabled = false }
    }
  })]
}
