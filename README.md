# SRE-F26 Проект: FileServer

Небольшой файловый сервер с аутентификацией по пользовательскому имени и паролю с логикой на Go и пользовательским интерфейсом HTML/CSS/JavaScript. Пользователи могут просматривать, загружать, переименовывать и удалять свои файлы. Для хранения пользовательских данных, метаданных файлов, сессий и ограничений на запросы используется PostgreSQL. Файлы сохраняются в локальном S3-совместимом хранилище (ограничение: до 50 MiB на файл).

![Главная страница](docs/figures/01-fileserver-main-page.png)

## Архитектура

### Стек реализации

**Back-end:** Go _(`net/http`, `pgx/v5`, `goose`, `minio-go`)_  
**Front-end:** HTML, CSS, JavaScript  
**Хранилище:**
- PostgreSQL _(пользовательские данные, метаданные файлов, данные сессии)_
- SeaweedFS _(данные файлов)_

**Логирование:** Vector _(сбор и отправка)_, VictoriaLogs _(хранение и запросы)_  
**Метрики:** VictoriaMetrics _(сбор и хранение)_  
**Визуализация:** Grafana

**Контейнеризация:** Docker  
**Оркестрация:** Kubernetes

### Диаграмма

![Архитектура](docs/figures/02-fileserver-architecture.png)

## Запуск

**Требования:** Bash, Minikube 1.39.0+, Helm, Docker, Make.

### Первый запуск

`scripts/install.sh`:
- Проверяет наличие требуемых компонентов
- Запускает Minikube с пробросом HTTP-порта для Ingress
- Собирает Docker-образ и подгружает его в Minikube
- Вызывает `make bootstrap` и `make deploy`
- Генерирует секреты и загружает их в `kubectl`

**Важно:**
- Для генерации секретов Alertmanager требуются Telegram **токен бота** и **ID чата** _([инструкция](https://sitogon.ru/blog/252-kak-sozdat-telegram-bot-poluchit-ego-token-i-chat-id))_.
- Установочный скрипт запросит их из **стандартного ввода**.

```bash
bash scripts/install.sh
```

#### Доступ к внутренним сервисам

| Сервис            | Команда для проброса порта                                                                                |
|-------------------|-----------------------------------------------------------------------------------------------------------|
| Grafana           | `minikube kubectl -- -n observability port-forward svc/grafana 3000:3000`                                 |
| VictoriaLogs      | `minikube kubectl -- -n observability port-forward svc/victorialogs 9428:9428`                            |
| VictoriaMetrics   | `minikube kubectl -- -n observability port-forward svc/vmsingle-victoria-metrics-single-server 8428:8428` |
| VMAlert           | `minikube kubectl -- -n observability port-forward svc/vmalert 8880:8880`                                 |
| Alertmanager      | `minikube kubectl -- -n observability port-forward svc/alertmanager 9093:9093`                            |

### Обслуживание

- **Очистка** - удаление истёкших сессий, ограничений запросов и незавершённых файловых операций. Автоматически выполняется каждые 15 минут.
- **Аудит** - проверка согласованности метаданных PostgreSQL и объектов S3 без удаления данных.

Ручной запуск:

```bash
make maintenance-cleanup
make maintenance-audit
```

## Обновление

### Обновление образа

1. Указать текущий и новый образы:

    ```bash
    export LIVE_IMAGE="<текущий-образ>"
    export NEW_IMAGE="<новый-образ>"
    ```

2. Выбрать стратегию обновления:

    ```bash
    # Rolling
    make rollout STRATEGY=rolling

    # Blue/green
    make rollout STRATEGY=blue-green ACTIVE=new

    # Canary
    make rollout STRATEGY=canary LIVE_WEIGHT=90 NEW_WEIGHT=10
    make rollout STRATEGY=canary LIVE_WEIGHT=50 NEW_WEIGHT=50
    make rollout STRATEGY=canary LIVE_WEIGHT=0 NEW_WEIGHT=100

    # A/B (X-User-Group: beta)
    make rollout STRATEGY=ab

    # Shadow (зеркалирование запросов)
    make rollout STRATEGY=shadow
    ```

### Откат

- Для Rolling необходимо восстановить предыдущий образ:

    ```bash
    minikube kubectl -- -n fileserver rollout undo deployment/fileserver-deployment-blue
    ```

- Для остальных стратегий достаточно выполнить:

    ```bash
    make rollback
    ```

Команда возвращает весь трафик на live-версию, сбрасывает правила маршрутизации и удаляет ресурсы new-версии.

### Применение новых манифестов

```bash
make deploy
```

## Тестирование

### Проверка кода

Проверка форматирования Go, статический анализ (`go vet`), запуск Go-тестов и Python unit-тестов.

```bash
make check
```

### Пробер

- **Позволяет протестировать систему под _нормальной_ нагрузкой** - 1 worker шлёт не более одного запроса в секунду.
- **Провести стресс-тестирование** - 16 worker'ов параллельно делают запросы без задержек между двумя последовательными запросами.

```bash
make probe MODE=normal                          # 1 worker, файл 4 KiB
make probe MODE=stress TARGET_URL=127.0.0.1     # 16 worker'ов, файл 8 MiB
```
