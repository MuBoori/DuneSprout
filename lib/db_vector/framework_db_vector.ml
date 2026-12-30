include Framework_db.Vector
module Schema = Framework_db.Schema.Vector
module Public = Framework_db.Postgres.Vector_read
let tenant = Framework_db.Postgres.Tenant.nearest_vector
let shared_tenant = Framework_db.Postgres.Shared_tenant.nearest_vector
