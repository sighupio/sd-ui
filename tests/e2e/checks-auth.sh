#!/usr/bin/env bash
# ============================================================================
# checks-auth.sh — AUTH category checks (sourced by validate.sh).
#
# Defines checks_auth(); uses lib.sh's probe/record/CRIT.
#
# Plugins depending on the auth module:
#   • sd-core -> Gangplank link from sd-spec. On Kind Gangplank comes from the
#                gangplank kustomize plugin (always installed), not from
#                oidcKubernetesAuth: apply-sd-spec.sh lists it for the plugin too.
# ============================================================================

_GANGPLANK_INGRESS="/apis/networking.k8s.io/v1/namespaces/kube-system/ingresses/gangplank"

# sd-core Gangplank link listed in sd-spec, pointing at the plugin's ingress host.
_gangplank_link() {
  local url host
  CRIT=notok
  url="$(config_link_url auth "Gangplank")"
  [ -n "$url" ] || return 0
  probe "$_GANGPLANK_INGRESS"
  [ "$PROBE_STATUS" = "200" ] || return 0
  host="$(jq -r '.spec.rules[0].host // ""' < "$PROBE_BODY_FILE" 2>/dev/null)"
  [ "$url" = "https://$host" ] && CRIT=ok || CRIT=notok
}

checks_auth() {
  _gangplank_link
  record "auth: sd-core Gangplank link (sd-spec)" "$CRIT" must "sd-spec link vs ingress host"
}
