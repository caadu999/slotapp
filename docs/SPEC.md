# SlotGuard: SaaS de agendamento online com integridade garantida no banco

**Categoria:** SaaS B2B · Scheduling API · Gestão de disponibilidade
**Stack:** Python 3.12+ · FastAPI · Pydantic v2 · SQLAlchemy 2.0 · Alembic · PostgreSQL · Docker Compose · Pytest

---

## 1. O produto web e o problema real

Uma API de agendamento online para clínicas, barbearias, consultorias e prestadores de serviços.

Pequenas empresas organizam horários por WhatsApp e planilhas, o que gera conflitos de agenda, reservas duplicadas, cancelamentos desorganizados e dificuldade de gerenciar vários profissionais. O SlotGuard permite que cada empresa publique sua agenda e receba reservas respeitando horários de funcionamento, duração dos serviços, folgas e a disponibilidade de cada profissional.

**Decisão de produto:** o cliente final **não tem conta**. Ele agenda informando nome, e-mail e telefone, e gerencia a reserva por um link com token seguro. Isso mantém o fluxo público sem atrito, que é o ponto central do produto.

---

## 2. Recursos web em destaque

- Autenticação JWT com access e refresh tokens (refresh com rotação e revogação)
- Multi-tenancy por organização (coluna `organization_id`, isolamento garantido por dependência do FastAPI)
- RBAC com dois papéis autenticados: `admin` e `professional`
- Endpoints públicos de disponibilidade e agendamento, sem login
- Rate limiting nos endpoints públicos (`slowapi`)
- Fusos horários com `zoneinfo` e `TIMESTAMPTZ` (tudo em UTC no banco, conversão na borda)
- Cancelamento e reagendamento por token, com antecedência mínima configurável por organização
- Notificações por e-mail com `BackgroundTasks` (MailHog no Compose)
- Paginação por cursor e filtros dinâmicos na listagem de agendamentos

---

## 3. Modelagem principal

| Tabela | Responsabilidade |
|---|---|
| `organizations` | Empresas na plataforma (nome, slug público, timezone, antecedência mínima de cancelamento) |
| `users` | Admins e profissionais (`organization_id`, role, timezone, senha com hash) |
| `services` | Serviços oferecidos (nome, duração, buffer entre atendimentos, ativo) |
| `availability_rules` | Janelas recorrentes por profissional (dia da semana, início, fim) |
| `time_off` | Folgas, feriados e bloqueios pontuais (`starts_at`, `ends_at`) |
| `appointments` | Reservas (profissional, serviço, dados do cliente, `starts_at`, `ends_at`, status, hash do token de gestão) |
| `refresh_tokens` | Tokens de renovação (hash, expiração, revogação) |

> Se um profissional puder atuar em mais de uma organização, será necessária uma tabela `memberships`. Neste projeto, `organization_id` fica direto em `users`, e a escolha é documentada no README.

### Diagrama (Mermaid)

```mermaid
erDiagram
    organizations ||--o{ users : possui
    organizations ||--o{ services : oferece
    users ||--o{ availability_rules : define
    users ||--o{ time_off : registra
    users ||--o{ appointments : atende
    services ||--o{ appointments : "é reservado em"
    users ||--o{ refresh_tokens : emite

    organizations {
        uuid id PK
        string name
        string slug UK
        string timezone
        int min_notice_minutes
    }
    users {
        uuid id PK
        uuid organization_id FK
        string email UK
        string password_hash
        string role
        string timezone
    }
    services {
        uuid id PK
        uuid organization_id FK
        string name
        int duration_minutes
        int buffer_minutes
        bool active
    }
    availability_rules {
        uuid id PK
        uuid professional_id FK
        int weekday
        time start_time
        time end_time
    }
    time_off {
        uuid id PK
        uuid professional_id FK
        timestamptz starts_at
        timestamptz ends_at
    }
    appointments {
        uuid id PK
        uuid professional_id FK
        uuid service_id FK
        string client_name
        string client_email
        string client_phone
        timestamptz starts_at
        timestamptz ends_at
        string status
        string token_hash UK
    }
    refresh_tokens {
        uuid id PK
        uuid user_id FK
        string token_hash UK
        timestamptz expires_at
        timestamptz revoked_at
    }
```

---

## 4. Regra de negócio crítica

Dois clientes não podem reservar intervalos sobrepostos para o mesmo profissional, mesmo com requisições simultâneas. A garantia fica **no banco**, não na aplicação:

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

ALTER TABLE appointments
ADD CONSTRAINT no_overlapping_appointments
EXCLUDE USING gist (
  professional_id WITH =,
  tstzrange(starts_at, ends_at) WITH &&
) WHERE (status IN ('pending', 'confirmed'));
```

- O `WHERE` faz com que agendamentos cancelados **não bloqueiem** o horário.
- Na aplicação, capture o `IntegrityError` e devolva `409 Conflict`.
- No **reagendamento**, atualize a mesma linha dentro de uma transação: a constraint valida o novo intervalo e o horário antigo é liberado atomicamente.

```
Cliente A (14h) ─┐
                 ├─► POST /public/.../appointments ─► Transação + EXCLUDE CONSTRAINT
Cliente B (14h) ─┘                                      ├─► 201 Created  (reserva confirmada)
                                                        └─► 409 Conflict (horário indisponível)
```

---

## 5. Fluxogramas do SaaS

### 5.1 Visão geral da plataforma

```mermaid
flowchart LR
    subgraph Publico["Acesso público (sem login)"]
        C["Cliente final"]
    end

    subgraph Privado["Acesso autenticado (JWT)"]
        A["Admin"]
        P["Profissional"]
    end

    C -->|"consulta serviços e slots"| PUB["Rotas /public"]
    C -->|"reserva, cancela e reagenda por token"| PUB
    PUB --> RL["Rate limiting - slowapi"]
    RL --> SVC["Camada de serviços - regras de negócio"]

    A -->|"login"| AUTH["Rotas /auth"]
    P -->|"login"| AUTH
    AUTH -->|"access + refresh token"| PRIV["Rotas privadas"]
    PRIV --> RBAC["RBAC + isolamento por organization_id"]
    RBAC --> SVC

    SVC --> DB[("PostgreSQL - EXCLUDE constraint")]
    SVC -.->|"BackgroundTasks"| MAIL["E-mails - MailHog"]
```

### 5.2 Fluxo de agendamento (público)

```mermaid
flowchart TD
    A(["Cliente abre a agenda da organização"]) --> B["GET /public/org_slug/services"]
    B --> C["Escolhe serviço e profissional"]
    C --> D["GET availability com service_id, date e tz"]
    D --> E["API calcula slots livres"]
    E --> E1["Regras de disponibilidade menos time_off menos agendamentos ativos, em UTC"]
    E1 --> F["Slots convertidos para o fuso do cliente"]
    F --> G["Cliente escolhe um slot e informa nome, e-mail e telefone"]
    G --> H["POST /public/org_slug/appointments"]
    H --> I{"Dentro do limite de requisições?"}
    I -->|"Não"| I1["429 Too Many Requests"]
    I -->|"Sim"| J{"Dados válidos? Serviço e profissional da organização?"}
    J -->|"Não"| J1["422 ou 404"]
    J -->|"Sim"| K{"Slot dentro da disponibilidade e fora de time_off?"}
    K -->|"Não"| K1["409 ou 422: horário indisponível"]
    K -->|"Sim"| L["INSERT em appointments dentro de uma transação"]
    L --> M{"EXCLUDE constraint aceita o intervalo?"}
    M -->|"Violou: IntegrityError"| M1["409 Conflict: horário já reservado"]
    M -->|"OK"| N["COMMIT e 201 Created com link de gestão"]
    N --> O["BackgroundTasks envia e-mail de confirmação"]
    M1 --> P(["Cliente escolhe outro horário"])
    P --> D
```

### 5.3 Concorrência: dois clientes, mesmo horário

```mermaid
sequenceDiagram
    participant A as Cliente A
    participant B as Cliente B
    participant API as FastAPI
    participant DB as PostgreSQL

    A->>API: POST appointments 14h
    B->>API: POST appointments 14h
    API->>DB: INSERT 14h (transação A)
    API->>DB: INSERT 14h (transação B)
    DB-->>API: A: OK, constraint satisfeita
    DB-->>API: B: IntegrityError, intervalo sobreposto
    API-->>A: 201 Created
    API-->>B: 409 Conflict
```

### 5.4 Cancelamento e reagendamento (por token)

```mermaid
flowchart TD
    A(["Cliente abre o link de gestão com token"]) --> B["GET /public/appointments/token"]
    B --> C{"Token válido? Hash encontrado?"}
    C -->|"Não"| C1["404 Not Found"]
    C -->|"Sim"| D{"Ação escolhida"}

    D -->|"Cancelar"| E{"Respeita a antecedência mínima da organização?"}
    E -->|"Não"| E1["403 ou 422: prazo de cancelamento expirado"]
    E -->|"Sim"| F["status = cancelled: horário liberado pelo WHERE da constraint"]
    F --> G["E-mail de cancelamento em background"]

    D -->|"Reagendar"| H{"Respeita a antecedência mínima?"}
    H -->|"Não"| H1["403 ou 422: prazo de reagendamento expirado"]
    H -->|"Sim"| I["Cliente escolhe novo slot"]
    I --> J["UPDATE da mesma linha em transação"]
    J --> K{"Constraint aceita o novo intervalo?"}
    K -->|"Não"| K1["409 Conflict: mantém o horário original"]
    K -->|"Sim"| L["COMMIT: antigo liberado e novo reservado atomicamente"]
    L --> M["E-mail de reagendamento em background"]
```

### 5.5 Autenticação JWT com refresh token rotativo

```mermaid
flowchart TD
    A(["POST /auth/login"]) --> B{"Credenciais corretas?"}
    B -->|"Não"| B1["401 Unauthorized"]
    B -->|"Sim"| C["Gera access token curto e refresh token"]
    C --> D["Salva hash do refresh em refresh_tokens"]
    D --> E(["Cliente usa o access token nas rotas privadas"])
    E --> F{"Access token expirou?"}
    F -->|"Não"| E
    F -->|"Sim"| G["POST /auth/refresh"]
    G --> H{"Refresh válido, não expirado e não revogado?"}
    H -->|"Não"| H1["401: novo login necessário"]
    H -->|"Sim"| I["Revoga o refresh usado e emite um novo par de tokens"]
    I --> E
    E --> J(["POST /auth/logout: revoga o refresh token"])
```

---

## 6. Endpoints estratégicos

### Públicos (sem login, com rate limiting)

| Método | Endpoint | Função |
|---|---|---|
| GET | `/public/{org_slug}/services` | Lista serviços da organização |
| GET | `/public/{org_slug}/professionals/{id}/availability?service_id=&date=&tz=` | Slots livres no fuso do cliente |
| POST | `/public/{org_slug}/appointments` | Cria reserva (retorna o link de gestão) |
| GET | `/public/appointments/{token}` | Consulta a reserva pelo token |
| POST | `/public/appointments/{token}/cancel` | Cancela (respeita a antecedência mínima) |
| POST | `/public/appointments/{token}/reschedule` | Reagenda (respeita a antecedência mínima) |

### Privados (JWT + RBAC)

| Método | Endpoint | Quem acessa |
|---|---|---|
| POST | `/auth/login`, `/auth/refresh`, `/auth/logout` | Todos |
| GET | `/appointments?date=2026-12-15&status=&cursor=` | `admin` (todos da org) e `professional` (só os seus) |
| POST/PUT | `/services`, `/availability-rules`, `/time-off` | `admin`; `professional` apenas na própria agenda |
| POST | `/users` | `admin` |

### Matriz de permissões

| Ação | Admin | Profissional | Cliente (token) |
|---|:---:|:---:|:---:|
| Gerenciar usuários da organização | ✅ | ❌ | ❌ |
| Gerenciar serviços | ✅ | ❌ | ❌ |
| Gerenciar a própria disponibilidade e folgas | ✅ | ✅ | ❌ |
| Gerenciar disponibilidade de outros profissionais | ✅ | ❌ | ❌ |
| Listar todos os agendamentos da organização | ✅ | ❌ | ❌ |
| Listar os próprios agendamentos | ✅ | ✅ | ❌ |
| Consultar disponibilidade e criar reserva | — | — | ✅ (público) |
| Consultar, cancelar e reagendar a própria reserva | — | — | ✅ (via token) |

---

## 7. Fases de desenvolvimento

| Fase | Entregas |
|---|---|
| **1. MVP** | Setup (Docker, Alembic, CI), organizações, auth JWT, serviços, regras de disponibilidade, cálculo de slots, agendamento com a constraint e o teste de concorrência |
| **2. Cancelamento e e-mails** | Cancelamento e reagendamento por token com antecedência mínima, e-mails em background |
| **3. Robustez** | Rate limiting, `time_off`, testes de isolamento entre organizações |
| **4. Opcional** | Webhook de saída `appointment.created` com assinatura HMAC |

> Se o tempo apertar, pare ao final da Fase 2 e o projeto continua forte.

### Ordem sugerida de implementação

1. Setup: Docker, FastAPI, SQLAlchemy 2.0, Alembic e CI
2. Organizações, usuários e auth JWT (access + refresh)
3. Serviços e regras de disponibilidade
4. Cálculo de slots e endpoint público de disponibilidade
5. Agendamento com a exclusion constraint e o teste de concorrência
6. Cancelamento e reagendamento com token e antecedência
7. E-mails em background
8. Rate limiting, `time_off` e testes de isolamento
9. README, coleção Postman e deploy

---

## 8. Testes que viram cartão de visitas

1. **Concorrência:** 20 requisições simultâneas no mesmo slot resultam em 1 `201` e 19 `409`
2. **Isolamento entre organizações:** usuário da Org A não lê nem altera nada da Org B
3. **Fuso horário:** profissional em `America/Sao_Paulo`, cliente consultando de `Europe/Lisbon`, com slots corretos
4. **Antecedência:** cancelar ou reagendar fora do prazo retorna erro claro
5. **Cancelamento libera o horário:** após cancelar, o mesmo slot pode ser reservado novamente

---

## 9. Diferencial de portfólio

### `demo_concurrency.py`

Dispara 20 requisições simultâneas (`asyncio` + `httpx`) tentando reservar o mesmo horário e imprime:

```
20 requisições simultâneas para o mesmo slot (14:00)
✔ 1 reserva confirmada  (201)
✔ 19 conflitos tratados (409)
✔ 0 reservas duplicadas no banco
```

O script termina consultando o banco para provar a contagem final.

### Para o recrutador testar em 2 minutos

- `docker compose up` sobe API, PostgreSQL e MailHog, com migrations e seed automáticos
- Seed com organização, profissional e serviços demo, para testar direto no Swagger
- Swagger com exemplos reais de request/response
- Coleção Postman/Insomnia na pasta `/docs`
- E-mails de confirmação visíveis no MailHog (`localhost:8025`)
- Badges de cobertura de testes e CI (ruff + Pytest) no GitHub Actions
- Deploy opcional (Render, Railway ou Fly.io) com link do Swagger no README

---

## 10. Seções obrigatórias do README

- **Decisões técnicas:** por que exclusion constraint e não lock na aplicação; por que cliente sem conta (token em vez de login); por que multi-tenancy por coluna; por que armazenar tudo em UTC
- **Diagrama Mermaid** da modelagem
- **Matriz de permissões** por papel
- **Limitações conhecidas e próximos passos:** sem pagamentos, sem integração com Google Calendar, sem lembretes por WhatsApp, sem multi-organização por profissional, rate limiting em memória (vale por processo; em produção, usar Redis como backend do `slowapi`), e-mails com `BackgroundTasks` sem retry ou persistência (para entrega garantida, migrar para uma fila como Celery ou ARQ)

---

## 11. Estrutura de pastas sugerida

```
slotguard/
├── app/
│   ├── main.py
│   ├── core/            # config, segurança, dependências, rate limit
│   ├── db/              # sessão, base, models
│   ├── models/
│   ├── schemas/         # Pydantic v2
│   ├── routers/         # auth, users, services, availability, appointments, public
│   ├── services/        # regras de negócio (slots, agendamento, e-mails)
│   └── repositories/    # queries sempre filtradas por organization_id
├── migrations/          # Alembic (inclui a exclusion constraint)
├── tests/
│   ├── test_concurrency.py
│   ├── test_tenant_isolation.py
│   ├── test_timezones.py
│   └── test_notice_rules.py
├── scripts/
│   ├── seed.py
│   └── demo_concurrency.py
├── docs/                # coleção Postman/Insomnia
├── docker-compose.yml
├── Dockerfile
└── README.md
```

---

## 12. O que o recrutador enxerga

Um desenvolvedor que entende condições de corrida, transações, integridade relacional, semântica HTTP, isolamento de dados entre clientes e tratamento correto de fuso horário, e que sabe documentar as próprias decisões.
