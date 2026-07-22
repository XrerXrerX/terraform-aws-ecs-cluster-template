-- ---------------------------------------------------------------------------
-- One-time database bootstrap.
--
-- The RDS instance is created with the default database "your-project-name".
-- The AI services use their own logical databases on the SAME instance.
-- Run this ONCE after `terraform apply` against the master connection.
--
-- How to run (RDS is private — run from inside the VPC):
--   Option A) SSM Session Manager onto an ECS instance, then:
--     psql "postgresql://rhadmin:<DB_PASSWORD>@<rds_endpoint>:5432/your-project-name" -f create-databases.sql
--   Option B) A one-off ECS task / bastion with psql installed.
--
-- Get the password:
--   aws ssm get-parameter --name /your-project-name-prod/DB_PASSWORD --with-decryption \
--     --query Parameter.Value --output text
-- ---------------------------------------------------------------------------

SELECT 'CREATE DATABASE ai_grading'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'ai_grading')\gexec

SELECT 'CREATE DATABASE ai_interview'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'ai_interview')\gexec

-- App-level migrations run automatically on container start:
--   backend      -> php artisan migrate           (your-project-name db)
--   ai-grading   -> alembic upgrade head          (ai_grading db)
--   ai-interview -> sequelize db:migrate          (ai_interview db)
