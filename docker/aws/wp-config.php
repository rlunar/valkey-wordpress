<?php
/**
 * WordPress configuration for AWS. Every value comes from the ECS task
 * environment; secrets are injected by ECS from AWS Secrets Manager.
 */

$wpv_env = static function ( string $name, ?string $default = null ): ?string {
	$value = getenv( $name );
	return ( false === $value || '' === $value ) ? $default : $value;
};

define( 'DB_NAME', $wpv_env( 'WORDPRESS_DB_NAME', 'wordpress' ) );
define( 'DB_USER', $wpv_env( 'WORDPRESS_DB_USER' ) );
define( 'DB_PASSWORD', $wpv_env( 'WORDPRESS_DB_PASSWORD' ) );
define( 'DB_HOST', $wpv_env( 'WORDPRESS_DB_HOST' ) . ':' . $wpv_env( 'WORDPRESS_DB_PORT', '3306' ) );
define( 'DB_CHARSET', 'utf8mb4' );
define( 'DB_COLLATE', '' );
// The data host's MariaDB enforces require_secure_transport (auto-generated certificate).
define( 'MYSQL_CLIENT_FLAGS', MYSQLI_CLIENT_SSL );

// Keys and salts derived from one random seed held in Secrets Manager.
$wpv_seed = (string) $wpv_env( 'WP_SALT_SEED' );
if ( strlen( $wpv_seed ) < 32 ) {
	http_response_code( 503 );
	exit( 'WP_SALT_SEED is not configured.' );
}
foreach ( array( 'AUTH_KEY', 'SECURE_AUTH_KEY', 'LOGGED_IN_KEY', 'NONCE_KEY', 'AUTH_SALT', 'SECURE_AUTH_SALT', 'LOGGED_IN_SALT', 'NONCE_SALT' ) as $wpv_name ) {
	define( $wpv_name, hash_hmac( 'sha256', $wpv_name, $wpv_seed ) );
}
unset( $wpv_seed, $wpv_name );

$table_prefix = 'wp_';

// Every viewer request arrives through CloudFront, whose viewer policy is HTTPS-only
// (plain HTTP gets 403 at the edge), and the origin is reachable only from CloudFront.
// The CloudFront-Forwarded-Proto header does not survive the VPC origin + ALB hop,
// so trust the topology instead of a header.
$_SERVER['HTTPS'] = 'on';
$_SERVER['SERVER_PORT'] = '443';
// One public hostname (the CloudFront domain): never build URLs from the forwarded Host header.
$wpv_home_host = (string) parse_url( (string) $wpv_env( 'WP_HOME', '' ), PHP_URL_HOST );
if ( '' !== $wpv_home_host ) {
	$_SERVER['HTTP_HOST'] = $wpv_home_host;
	$_SERVER['SERVER_NAME'] = $wpv_home_host;
}
unset( $wpv_home_host );
define( 'WP_HOME', $wpv_env( 'WP_HOME' ) );
define( 'WP_SITEURL', $wpv_env( 'WP_HOME' ) );
define( 'FORCE_SSL_ADMIN', true );

// The image is immutable: no editors, no installs or updates from the dashboard.
define( 'DISALLOW_FILE_EDIT', true );
define( 'DISALLOW_FILE_MODS', true );
define( 'AUTOMATIC_UPDATER_DISABLED', true );
define( 'WP_DEBUG', false );

// Valkey Object Cache reads WP_VALKEY_* from the environment (Kubernetes ConfigMap and Secret):
// WP_VALKEY_HOST, WP_VALKEY_PORT, WP_VALKEY_PASSWORD, WP_VALKEY_TLS, WP_VALKEY_TLS_CA_FILE,
// WP_VALKEY_READ_FROM, WP_VALKEY_CLIENT_AZ. Nothing to define here.

if ( ! defined( 'ABSPATH' ) ) {
	define( 'ABSPATH', __DIR__ . '/' );
}
require_once ABSPATH . 'wp-settings.php';
