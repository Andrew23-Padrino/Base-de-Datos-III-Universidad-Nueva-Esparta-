// ============================================================
// mongo/init/01_mongo_schema.js
// Schema de MongoDB: Analytics de Eventos de Comportamiento
// Ejecutado automáticamente al iniciar el contenedor
// ============================================================

// Conectar a la base de datos de analytics
db = db.getSiblingDB('analytics_db');

// ─────────────────────────────────────────────────────────────
// CREAR USUARIO PARA FDW (mongo_fdw se conecta con este user)
// ─────────────────────────────────────────────────────────────
db.createUser({
    user: "fdw_reader",
    pwd:  "mongoFdw2024!",
    roles: [
        { role: "read", db: "analytics_db" }
    ]
});

// ─────────────────────────────────────────────────────────────
// COLECCIÓN: events
// Almacena eventos de comportamiento del usuario en tiempo real
// ─────────────────────────────────────────────────────────────
db.createCollection("events", {
    validator: {
        $jsonSchema: {
            bsonType: "object",
            required: ["customer_id", "event_type", "timestamp", "session_id"],
            properties: {
                customer_id:  { bsonType: "int",    description: "ID del cliente (igual que en PG/MySQL)" },
                event_type:   { bsonType: "string", enum: ["page_view","add_to_cart","remove_from_cart",
                                                             "purchase","search","product_view",
                                                             "checkout_start","checkout_abandon","review_submit"] },
                timestamp:    { bsonType: "date",   description: "Momento del evento UTC" },
                session_id:   { bsonType: "string", description: "ID de sesión del usuario" },
                product_id:   { bsonType: ["int","null"] },
                search_query: { bsonType: ["string","null"] },
                properties:   { bsonType: "object" }
            }
        }
    }
});

// Índices de MongoDB
db.events.createIndex({ customer_id: 1, timestamp: -1 });
db.events.createIndex({ event_type: 1, timestamp: -1 });
db.events.createIndex({ session_id: 1 });
db.events.createIndex({ product_id: 1, event_type: 1 });
db.events.createIndex({ timestamp: 1 }, { expireAfterSeconds: 7776000 }); // TTL 90 días

// ─────────────────────────────────────────────────────────────
// COLECCIÓN: sessions
// Resumen de sesiones agregadas
// ─────────────────────────────────────────────────────────────
db.createCollection("sessions");
db.sessions.createIndex({ customer_id: 1, started_at: -1 });
db.sessions.createIndex({ started_at: 1 });

// ─────────────────────────────────────────────────────────────
// COLECCIÓN: product_views_hourly
// Precalculado para reportes de tendencias
// ─────────────────────────────────────────────────────────────
db.createCollection("product_views_hourly");
db.product_views_hourly.createIndex({ hour_bucket: -1, product_id: 1 }, { unique: true });

// ─────────────────────────────────────────────────────────────
// DATOS DE PRUEBA — Generar 5000 eventos
// ─────────────────────────────────────────────────────────────
const EVENT_TYPES  = ["page_view","add_to_cart","product_view","purchase",
                       "search","checkout_start","checkout_abandon","review_submit"];
const SESSIONS     = Array.from({length: 200}, (_, i) => `sess-${String(i).padStart(4,'0')}`);
const NOW_MS       = new Date().getTime();
const DAY_MS       = 86400000;

let eventsBatch = [];

for (let i = 0; i < 5000; i++) {
    const customerId  = (i % 200) + 1;
    const eventType   = EVENT_TYPES[i % EVENT_TYPES.length];
    const daysAgo     = Math.floor(Math.random() * 30);
    const eventDate   = new Date(NOW_MS - daysAgo * DAY_MS - Math.random() * DAY_MS);
    const sessionId   = SESSIONS[i % SESSIONS.length];
    const productId   = eventType !== "search" ? (i % 50) + 1 : null;

    const event = {
        customer_id:  customerId,
        event_type:   eventType,
        timestamp:    eventDate,
        session_id:   sessionId,
        product_id:   productId,
        search_query: eventType === "search" ? `búsqueda término ${i % 30}` : null,
        properties: {
            page:          eventType === "page_view" ? `/product/${productId}` : null,
            referrer:      ["google","direct","email","social"][i % 4],
            device:        ["mobile","desktop","tablet"][i % 3],
            os:            ["iOS","Android","Windows","macOS"][i % 4],
            browser:       ["Chrome","Safari","Firefox","Edge"][i % 4],
            price_seen:    productId ? Math.round((50 + Math.random() * 2000) * 100) / 100 : null,
            cart_value:    eventType === "add_to_cart" ? Math.round(Math.random() * 5000 * 100) / 100 : null,
            quantity:      eventType === "purchase" ? Math.floor(Math.random() * 5) + 1 : null,
            revenue:       eventType === "purchase" ? Math.round(Math.random() * 3000 * 100) / 100 : null
        }
    };

    eventsBatch.push(event);

    // Insertar en lotes de 500
    if (eventsBatch.length === 500) {
        db.events.insertMany(eventsBatch);
        eventsBatch = [];
    }
}

if (eventsBatch.length > 0) {
    db.events.insertMany(eventsBatch);
}

// ─── Agregar sesiones resumidas ───────────────────────────────
const sessionDocs = SESSIONS.map((sid, i) => ({
    session_id:  sid,
    customer_id: (i % 200) + 1,
    started_at:  new Date(NOW_MS - Math.random() * 30 * DAY_MS),
    ended_at:    new Date(NOW_MS - Math.random() * 29 * DAY_MS),
    page_views:  Math.floor(Math.random() * 15) + 1,
    events_count: Math.floor(Math.random() * 25) + 1,
    converted:   Math.random() > 0.75,
    device:      ["mobile","desktop","tablet"][i % 3]
}));
db.sessions.insertMany(sessionDocs);

// ─── Precalcular product_views_hourly ─────────────────────────
const hoursAgo = 24;
for (let h = 0; h < hoursAgo; h++) {
    const bucket = new Date(NOW_MS - h * 3600000);
    bucket.setMinutes(0, 0, 0);

    for (let p = 1; p <= 10; p++) {
        db.product_views_hourly.updateOne(
            { hour_bucket: bucket, product_id: p },
            { $set: {
                hour_bucket: bucket,
                product_id:  p,
                views:       Math.floor(Math.random() * 100) + 1,
                unique_users: Math.floor(Math.random() * 50) + 1,
                add_to_cart: Math.floor(Math.random() * 20)
            }},
            { upsert: true }
        );
    }
}

print("✅ MongoDB analytics_db inicializado: " +
      db.events.countDocuments() + " eventos, " +
      db.sessions.countDocuments() + " sesiones");
