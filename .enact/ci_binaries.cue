package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	semantics_version: 1
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="047c3b7c9ce8dbd307bdafa491a64a402ffbc584aff069520800a01a1362b26f"; S_enve="3ba0c1e55a67866dee484db5bfe0631db509b0284b11043463a5aab51f47f07f"; S_loader="eec10a9aeeba79a401dc6fae9e3c7a3e8d5bded8fa6a92d215a481d8c0a65563" ;;
		  *) P=linux-x86_64; S_enact="4ae479d3cbc3a7a9a794d56c7befd580318434ccb995717c5279baf81123afdf"; S_enve="4d2e6ffb38b7a1e6020c2e9baf58daa116870d2c69083a5213045c36a727b7ed"; S_loader="e52501acbee8881d5330c103e6341c0291bd754a67ac367097cb31578ed87701" ;;
		esac
		tag="enact-bin-1522b9ee819e677e-cb-e21ae1a1dc65-fast"
		base="https://github.com/tonky/grafana/releases/download/$tag"
		dest="${ENACT_BINARIES_DIR:?}/$P"
		mkdir -p "$dest"
		bins=(enact enve enact-ebpf-loader)
		verify_bins() { local s="${2:-}"; printf '%s  %s\\n%s  %s\\n%s  %s\\n' "$S_enact" "$1/enact$s" "$S_enve" "$1/enve$s" "$S_loader" "$1/enact-ebpf-loader$s" | sha256sum -c --quiet -; }
		dl() { for b in "${bins[@]}"; do curl -fsSL --retry 4 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 120 "$base/$b-$P" -o "$1/$b$2"; done; }
		if [ -n "${ENACT_HOST_CACHE:-}" ] && [ -d "$ENACT_HOST_CACHE" ]; then
		  cdir="$ENACT_HOST_CACHE/shared/enact-bin/$tag/$P"
		  mkdir -p "$cdir"
		  ( flock -x 9
		    trap 'rm -f "$cdir"/*.tmp.$$' EXIT
		    if [ ! -f "$cdir/.complete" ] || ! verify_bins "$cdir"; then
		      rm -f "$cdir/.complete"
		      dl "$cdir" ".tmp.$$"
		      verify_bins "$cdir" ".tmp.$$"
		      for b in "${bins[@]}"; do chmod +x "$cdir/$b.tmp.$$" && mv -f "$cdir/$b.tmp.$$" "$cdir/$b"; done
		      touch "$cdir/.complete"
		    fi
		    cp -p "$cdir/enact" "$cdir/enve" "$cdir/enact-ebpf-loader" "$dest/"
		  ) 9>"$cdir/.lock"
		else
		  dl "$dest" "" && chmod +x "$dest/enact" "$dest/enve" "$dest/enact-ebpf-loader"
		fi
		verify_bins "$dest"
		"""
}
