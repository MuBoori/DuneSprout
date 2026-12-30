#ifndef FRAMEWORK_TEST_PQ_IDENTITY_H
#define FRAMEWORK_TEST_PQ_IDENTITY_H
/* Each qualification binary admits exactly one provisioned principal. */
#if defined(FWPQ_WAL_FIXTURE) && defined(FWPQ_OPERATOR)
#error "The WAL qualification profile is uninstalled"
#endif
#if (defined(FWPQ_DRIVER_FIXTURE) + defined(FWPQ_PRIMARY_FIXTURE) + defined(FWPQ_STANDBY_FIXTURE) + defined(FWPQ_WAL_FIXTURE)) > 1
#error "Select exactly one client profile"
#endif
#if defined(FWPQ_WAL_FIXTURE)
/* This profile is only compiled by the uninstalled WAL qualification. */
#define PROFILE_SERVER_DNS "wal-primary.db.test"
#define PROFILE_CLIENT_CN "framework-wal-receiver"
#define PROFILE_LOGIN "fw_wal_receiver"
#elif defined(FWPQ_PRIMARY_FIXTURE)
#define PROFILE_SERVER_DNS "primary.db.test"
#define PROFILE_CLIENT_CN "framework-primary-reader"
#define PROFILE_LOGIN "fw_primary_reader"
#elif defined(FWPQ_STANDBY_FIXTURE)
#define PROFILE_SERVER_DNS "standby.db.test"
#define PROFILE_CLIENT_CN "framework-standby-reader"
#define PROFILE_LOGIN "fw_standby_reader"
#elif defined(FWPQ_DRIVER_FIXTURE)
#define PROFILE_SERVER_DNS "db.test"
#define PROFILE_CLIENT_CN "framework-driver"
#define PROFILE_LOGIN "fw_driver"
#else
#define PROFILE_SERVER_DNS "db.test"
#define PROFILE_CLIENT_CN "framework-reader"
#define PROFILE_LOGIN "fw_reader"
#endif
#define PROFILE_DATABASE "postgres"
#endif
