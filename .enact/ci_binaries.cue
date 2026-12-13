package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	semantics_version: 1
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="9fc429d6f7a8de7e64994013533ddc1d1d474f84650f2e04afbdc44ebd9c0459"; S_enve="ff69a7cda4c0a1556ece20cff3620d755409d639a6a624c7691b8e0c7c58fc04"; S_loader="12eb1ebe323b1b1d10bad91d56e0555c23de91dc1027b97ccc44048fb7996b46" ;;
		  *) P=linux-x86_64; S_enact="18c00e61b2a6f6c1eb3506beb4f4be5145a5786538774972115864974782b3fa"; S_enve="7d0a340510538d9119551ab8a7257dc3584c8ce6b017e1133ca880aa1bcd346d"; S_loader="b98abc969f79da586911a74aa3a260f8faadb859a385a59ec9a18aafe1bfe5a1" ;;
		esac
		tag="enact-bin-dd6f487f61f8cace-cb-e21ae1a1dc65"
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
