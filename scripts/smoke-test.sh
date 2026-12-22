#!/usr/bin/env bash
# Instala um WordPress descartável em português, ativa dist/forma-elements.zip junto com addons
# populares e confere se tudo funciona. Se qualquer passo falhar, o robô NÃO publica a versão.
# Requer: php, um MySQL em 127.0.0.1 (usuário root, senha root, banco wp), curl, unzip e openssl.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WP_DIR="${WP_DIR:-/tmp/wp}"
PORT=8080
URL="http://127.0.0.1:$PORT"
ADMIN_PASSWORD="$(openssl rand -hex 16)"
ADDONS="elementskit-lite royal-elementor-addons essential-addons-for-elementor-lite happy-elementor-addons"
FAILED=0

# Falhas viram anotações (::error::), visíveis na página do robô mesmo sem login no GitHub.
trap 'echo "::error title=Comando falhou (linha $LINENO)::$BASH_COMMAND"' ERR

curl -sSL -o /tmp/wp-cli.phar https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
wp() { php -d memory_limit=512M /tmp/wp-cli.phar --path="$WP_DIR" "$@"; }
check() { if [ "$1" = "ok" ]; then echo "OK    $2"; else echo "::error title=Teste::FALHA $2"; FAILED=1; fi; }

echo "::group::Instalando WordPress em português"
rm -rf "$WP_DIR"
wp core download
wp config create --dbname=wp --dbuser=root --dbpass=root --dbhost=127.0.0.1 --skip-check
wp config set WP_DEBUG true --raw
wp config set WP_DEBUG_LOG true --raw
wp config set WP_DEBUG_DISPLAY false --raw
wp config set WP_MEMORY_LIMIT 512M
wp config set WP_MAX_MEMORY_LIMIT 512M
wp core install --url="$URL" --title=Smoke --admin_user=smoke --admin_password="$ADMIN_PASSWORD" \
  --admin_email=smoke@example.com --skip-email
wp language core install pt_BR --activate
wp core version
echo "::endgroup::"

echo "::group::Ativando Forma Elements"
unzip -q "$ROOT/dist/forma-elements.zip" -d "$WP_DIR/wp-content/plugins"
wp plugin activate forma-elements
wp eval '
  $bundled = WP_PLUGIN_DIR . "/forma-elements/bundled/";
  $checks = [
    "Elementor carregado"            => defined( "ELEMENTOR_VERSION" ),
    "PRO Elements carregado"         => class_exists( "ElementorPro\\Plugin" ),
    "Atualizador carregado"          => class_exists( "YahnisElsts\\PluginUpdateChecker\\v5\\PucFactory" ),
    "Atualizador do PRO desligado"   => false !== strpos( file_get_contents( $bundled . "pro-elements/updater/updater.php" ), "Forma Elements" ),
    "Lista de textos da marca"       => is_readable( $bundled . "brand-strings.json" ),
    "Compatibilidade addons"         => in_array( "elementor/elementor.php", get_option( "active_plugins" ), true ),
    "Forma Elements primeiro"        => get_option( "active_plugins" )[0] === "forma-elements/forma-elements.php",
    "Tradução baixada na ativação"   => (bool) glob( WP_LANG_DIR . "/plugins/elementor-pt_BR*" ),
  ];
  foreach ( $checks as $label => $ok ) {
    echo ( $ok ? "OK    " : "::error title=Teste::FALHA " ) . "$label\n";
  }
  echo "Elementor " . ELEMENTOR_VERSION . " + PRO Elements " . ELEMENTOR_PRO_VERSION . "\n";
  exit( in_array( false, $checks, true ) ? 1 : 0 );
' || FAILED=1
wp eval '
  $checks = [
    "Elementor em português"       => "Configurações" === __( "Settings", "elementor" ),
    "PRO usa tradução do Elementor" => "Título" === __( "Title", "elementor-pro" ),
    "Marca trocada nos textos"     => false === strpos( __( "Edit with Elementor", "elementor" ), "Elementor" ),
  ];
  foreach ( $checks as $label => $ok ) {
    echo ( $ok ? "OK    " : "::error title=Teste::FALHA " ) . "$label\n";
  }
  exit( in_array( false, $checks, true ) ? 1 : 0 );
' || FAILED=1
echo "::endgroup::"

echo "::group::Addons de Elementor"
# A ativação pelo WP-CLI respeita o "Requires Plugins: elementor" dos addons (WordPress 6.5+).
# Addon que o WordPress.org tirou do ar não dá para baixar: vira aviso e sai do teste. Qualquer
# outra falha (rede, erro na ativação) continua reprovando.
AVAILABLE=""
for addon in $ADDONS; do
  INFO=$(curl -sS --retry 3 "https://api.wordpress.org/plugins/info/1.0/$addon.json" || true)
  if grep -q '"error":"closed"' <<<"$INFO"; then
    echo "::warning title=Addon fora do ar::$addon foi fechado no WordPress.org e ficou fora deste teste"
  else
    AVAILABLE="$AVAILABLE $addon"
  fi
done
ADDONS="${AVAILABLE# }"
if [ -z "$ADDONS" ]; then check falha "nenhum addon disponível para testar"; fi
for addon in $ADDONS; do
  # Em dois passos: "install --activate" responde sucesso mesmo quando a ativação falha.
  if OUT=$(wp plugin install "$addon" 2>&1 && wp plugin activate "$addon" --debug=plugin 2>&1) \
    && wp plugin is-active "$addon"; then
    check ok "ativou $addon"
  else
    check falha "ativou $addon"
    echo "::warning title=Saída da ativação de $addon::$(tail -c 2500 <<<"$OUT" | tr '\n' '|')"
    if [ -f "$WP_DIR/wp-content/debug.log" ]; then
      echo "::warning title=debug.log após $addon::$(tail -c 2500 "$WP_DIR/wp-content/debug.log" | tr '\n' '|')"
    fi
  fi
done
ADDONS="$ADDONS" wp eval '
  $per_plugin = [];
  foreach ( \Elementor\Plugin::$instance->widgets_manager->get_widget_types() as $widget ) {
    $file = wp_normalize_path( ( new ReflectionClass( $widget ) )->getFileName() );
    if ( preg_match( "#/plugins/([^/]+)/#", $file, $m ) ) {
      $per_plugin[ $m[1] ] = ( $per_plugin[ $m[1] ] ?? 0 ) + 1;
    }
  }
  $missing = 0;
  foreach ( explode( " ", getenv( "ADDONS" ) ) as $addon ) {
    $count = $per_plugin[ $addon ] ?? 0;
    echo ( $count ? "OK    " : "::error title=Teste::FALHA " ) . "$addon registrou $count widgets\n";
    $missing += $count ? 0 : 1;
  }
  if ( $missing ) {
    // Pistas para achar a causa sem precisar do log completo.
    global $wp_filter;
    $hooked = [];
    foreach ( $wp_filter["elementor/widgets/register"]->callbacks ?? [] as $callbacks ) {
      foreach ( $callbacks as $callback ) {
        $f = $callback["function"];
        $hooked[] = is_array( $f ) ? ( is_object( $f[0] ) ? get_class( $f[0] ) : $f[0] ) : ( is_string( $f ) ? $f : "closure" );
      }
    }
    $eael = get_option( "eael_save_settings" );
    echo "::warning title=Diagnóstico dos addons::" . wp_json_encode( [
      "php"           => PHP_VERSION,
      "wp"            => get_bloginfo( "version" ),
      "widgets"       => $per_plugin,
      "ativos"        => get_option( "active_plugins" ),
      "eael_versao"   => defined( "EAEL_PLUGIN_VERSION" ) ? EAEL_PLUGIN_VERSION : null,
      "eael_caminho"  => defined( "EAEL_PLUGIN_PATH" ) ? EAEL_PLUGIN_PATH : null,
      "eael_opcao"    => is_array( $eael ) ? count( array_filter( $eael ) ) . "/" . count( $eael ) : $eael,
      "eael_iniciado" => class_exists( "Essential_Addons_Elementor\\Classes\\Bootstrap", false ),
      "ganchos"       => array_count_values( array_filter( $hooked, fn( $c ) => 0 !== strpos( $c, "Elementor" ) ) ),
    ] ) . "\n";
  }
  exit( $missing ? 1 : 0 );
' || FAILED=1
echo "::endgroup::"

echo "::group::Telas e página"
DATA='[{"id":"a1b2c3d","elType":"container","isInner":false,"settings":{},"elements":[
  {"id":"b1c2d3e","elType":"widget","widgetType":"heading","settings":{"title":"Forma smoke heading"},"elements":[]},
  {"id":"c1d2e3f","elType":"widget","widgetType":"animated-headline","settings":{"before_text":"Forma","highlighted_text":"Elements","after_text":"ok"},"elements":[]},
  {"id":"d1e2f3a","elType":"widget","widgetType":"elementskit-heading","settings":{},"elements":[]},
  {"id":"e1f2a3b","elType":"widget","widgetType":"ha-card","settings":{},"elements":[]}
]}]'
PAGE_ID=$(wp post create --post_type=page --post_status=publish --post_title=Smoke --porcelain)
wp post meta update "$PAGE_ID" _elementor_edit_mode builder
wp post meta update "$PAGE_ID" _elementor_version "$(wp eval 'echo ELEMENTOR_VERSION;')"
wp post meta update "$PAGE_ID" _elementor_data "$DATA"

php -d memory_limit=512M -S "127.0.0.1:$PORT" -t "$WP_DIR" >/tmp/php-server.log 2>&1 &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
sleep 2

HTML=$(curl -sS --fail "$URL/?page_id=$PAGE_ID")
NEEDLES=("Forma smoke heading" "elementor-widget-heading" "elementor-widget-animated-headline")
case " $ADDONS " in *" elementskit-lite "*) NEEDLES+=("elementor-widget-elementskit-heading") ;; esac
case " $ADDONS " in *" happy-elementor-addons "*) NEEDLES+=("elementor-widget-ha-card") ;; esac
for needle in "${NEEDLES[@]}"; do
  if grep -q "$needle" <<<"$HTML"; then check ok "página contém $needle"; else check falha "página contém $needle"; fi
done

# Painel logado: a tela Plugins não pode desativar os caminhos "fingidos" do Elementor.
# Sessão de administrador gerada pelo próprio WordPress (mais confiável que preencher o formulário de login).
SESSION=$(wp eval '
  $user = get_user_by( "login", "smoke" )->ID;
  $until = time() + HOUR_IN_SECONDS;
  echo AUTH_COOKIE . "=" . wp_generate_auth_cookie( $user, $until, "auth" ) . "; "
    . LOGGED_IN_COOKIE . "=" . wp_generate_auth_cookie( $user, $until, "logged_in" );
')
admin_get() { curl -sS -L -H "Cookie: $SESSION" "$URL$1"; }
page_title() {
  local title
  title=$(grep -o '<title>[^<]*' <<<"$1" | head -1 | sed 's/<title>//')
  echo "${title:-sem título; ${#1} bytes}"
}
# Logo após ativar, o Elementor e alguns addons redirecionam a primeira visita ao painel para
# telas de boas-vindas. Essas visitas "gastam" os redirecionamentos antes das conferências.
for warmup in 1 2 3; do
  curl -sS -o /dev/null -w "::notice title=Aquecimento do painel::HTTP %{http_code} %{redirect_url}\n" -H "Cookie: $SESSION" "$URL/wp-admin/" || true
  admin_get /wp-admin/ >/dev/null || true
done

PLUGINS_HTML=$(admin_get /wp-admin/plugins.php)
if grep -q 'data-plugin="forma-elements/forma-elements.php"' <<<"$PLUGINS_HTML"; then
  check ok "login no painel"
else
  check falha "login no painel (página: $(page_title "$PLUGINS_HTML"))"
fi
if grep -qiE "foi desativado devido a um erro|has been deactivated due to an error" <<<"$PLUGINS_HTML"; then
  check falha "tela Plugins sem erro de plugin desativado"
else
  check ok "tela Plugins sem erro de plugin desativado"
fi
if wp option get active_plugins --format=json | grep -q '"elementor/elementor.php"'; then
  check falha "caminhos fingidos não gravados no banco"
else
  check ok "caminhos fingidos não gravados no banco"
fi
if grep -q 'data-plugin="elementor/elementor.php"' <<<"$PLUGINS_HTML"; then
  check falha "tela Plugins não mostra o Elementor fingido como plugin"
else
  check ok "tela Plugins não mostra o Elementor fingido como plugin"
fi
HOME_REDIRECT=$(curl -sS -o /dev/null -w '%{redirect_url}' -H "Cookie: $SESSION" "$URL/wp-admin/admin.php?page=elementor-home")
if grep -q 'page=forma-elements' <<<"$HOME_REDIRECT"; then
  check ok "Home do Elementor redireciona para a Visão geral do Forma"
else
  check falha "Home do Elementor redireciona para a Visão geral do Forma (destino: ${HOME_REDIRECT:-nenhum})"
fi
OVERVIEW_HTML=$(admin_get "/wp-admin/admin.php?page=forma-elements")
if grep -q 'class="forma-app"' <<<"$OVERVIEW_HTML"; then
  check ok "tela Visão geral do Forma"
else
  check falha "tela Visão geral do Forma (página: $(page_title "$OVERVIEW_HTML"))"
fi
EDITOR_HTML=$(admin_get "/wp-admin/post.php?post=$PAGE_ID&action=elementor")
if grep -q "forma-elements-editor-css" <<<"$EDITOR_HTML" && grep -q "elementor-editor-wrapper-v2\|elementor-panel" <<<"$EDITOR_HTML"; then
  check ok "editor abre com o tema Forma"
else
  check falha "editor abre com o tema Forma (página: $(page_title "$EDITOR_HTML"))"
fi
echo "::endgroup::"

LOG="$WP_DIR/wp-content/debug.log"
if [ -f "$LOG" ] && grep -q "PHP Fatal" "$LOG"; then
  check falha "debug.log sem erro fatal"
  grep "PHP Fatal" "$LOG"
else
  check ok "debug.log sem erro fatal"
fi

exit $FAILED
