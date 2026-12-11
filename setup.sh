#!/bin/bash
# =============================================================================
# setup.sh - Bootstrap + Instalador interativo MigraBKP
# Versao: 2.17
#
# Uso:
#   curl -fsSLO https://raw.githubusercontent.com/MigraTI/bkp-oracle-instalador/main/setup.sh
#   bash setup.sh <ORACLE_SID>
#
# O setup.sh e publico, mas os scripts da rotina nao: eles vem num pacote
# cifrado (migrabkp.tar.gz) que so abre com a CHAVE DO DIA. A chave muda todo
# dia as 00:00 UTC (21:00 em Brasilia) e fica em:
#   MigraTI/BackupOracle -> Settings -> Secrets and variables -> Actions
#   -> Variables -> DIST_KEY_TODAY
# Sem a chave valida o setup encerra antes de alterar qualquer coisa no servidor.
#
# Para atualizar uma instalacao existente, basta executar novamente - as
# configuracoes do migra.conf sao detectadas e mantidas automaticamente.
#
# Variaveis opcionais:
#   MIGRA_PACOTE=/caminho/migrabkp.tar.gz  usa um pacote local (servidor sem internet)
#   MIGRA_BRANCH=nome                      baixa o pacote de outro branch
#
# Pre-requisitos:
#   - Executar como root
#   - curl, openssl, tar e sha256sum disponiveis no servidor
#   - Acesso a api.github.com (ou MIGRA_PACOTE)
# =============================================================================

VERSION=2.17
ERROS=0
SKIP_WIZARD=0   # 1 = modo atualizacao (mantém config existente, pula wizard)
NOVO_PARAM="__NOVO__"    # sentinel: parametro novo, obriga pergunta mesmo em SKIP_WIZARD
#
# ╔══════════════════════════════════════════════════════════════════╗
# ║  GUIA: como adicionar um novo parametro em versoes futuras      ║
# ║  Apenas 2 lugares para editar - ambos neste mesmo arquivo:      ║
# ║                                                                  ║
# ║  LUGAR 1 - heredoc do migra.conf (busque: "cat > .*migra.conf") ║
# ║    Dentro do heredoc, va ate a secao tematica correta           ║
# ║    (ex: SECAO 2 para backup logico, SECAO 4 para RMAN...)       ║
# ║    e adicione a linha de export:                                 ║
# ║       export NOVO_VAR=${W_NOVO_VAR}                             ║
# ║                                                                  ║
# ║  LUGAR 2 - Wizard de perguntas (busque: "PERGUNTA \"X/9\"")     ║
# ║    Va ate a secao correspondente (1/9 Oracle, 3/9 Logico...)    ║
# ║    e adicione a linha de pergunta:                               ║
# ║       ask_mapped    "Descricao" NOVO_VAR W_NOVO_VAR "default"  ║
# ║       ask_yn_mapped "S/N?"      NOVO_VAR W_NOVO_VAR "S"        ║
# ║                                                                  ║
# ║  Comportamento automatico apos isso:                             ║
# ║    - Instalacao nova           -> usa "default" fornecido        ║
# ║    - Atualizacao (param existe) -> aceita valor do conf          ║
# ║    - Atualizacao (param NOVO)  -> [NOVO] amarelo, obriga fill   ║
# ╚══════════════════════════════════════════════════════════════════╝

# >>> PACOTE >>>
# ------------------------------------------------------------------------------
# Pacote cifrado do MigraBKP
#   Publicado diariamente em MigraTI/bkp-oracle-instalador (publico) pelo
#   workflow rotate-dist-key.yml do repositorio privado MigraTI/BackupOracle.
#   Cifrado com a chave do dia: HMAC-SHA256(DIST_MASTER_SECRET, AAAAMMDD).
#   Nao ha token no script: o download e anonimo e o pacote e ilegivel sem a chave.
# ------------------------------------------------------------------------------
GH_OWNER="MigraTI"
GH_REPO="bkp-oracle-instalador"
GH_BRANCH="${MIGRA_BRANCH:-main}"
_PKG_DIR=""
_PKG_ERRO=""
_PKG_VERSAO="?"

_pkg_limpa(){ [ -n "${_PKG_DIR}" ] && rm -rf -- "${_PKG_DIR}"; }

# _obter_pacote <chave> : baixa (ou copia MIGRA_PACOTE), valida e decifra em ${_PKG_DIR}/plain
# Retorno: 0 ok | 1 chave invalida | 2 falha no download ou pacote invalido (${_PKG_ERRO})
_obter_pacote(){
    local _key="$1" _pkg _code _e _enc _name _n_enc _n_sum
    _PKG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/.migrabkp.XXXXXXXX") || { _PKG_ERRO="Falha ao criar diretorio temporario"; return 2; }
    chmod 700 "${_PKG_DIR}"
    _pkg="${_PKG_DIR}/migrabkp.tar.gz"

    if [ -n "${MIGRA_PACOTE:-}" ]; then
        cp -- "${MIGRA_PACOTE}" "${_pkg}" 2>/dev/null || { _PKG_ERRO="Nao foi possivel ler ${MIGRA_PACOTE}"; return 2; }
    else
        # API do GitHub (e nao raw.githubusercontent): sem cache, sempre o pacote do dia
        _code=$(curl -sSL -H 'Accept: application/vnd.github.v3.raw' -o "${_pkg}" -w '%{http_code}' \
            "https://api.github.com/repos/${GH_OWNER}/${GH_REPO}/contents/migrabkp.tar.gz?ref=${GH_BRANCH}" 2>/dev/null)
        case "${_code}" in
            200) ;;
            403|429) _PKG_ERRO="O GitHub limitou os downloads deste IP (HTTP ${_code}). Tente de novo em alguns minutos."; return 2 ;;
            *) _PKG_ERRO="Falha ao baixar o pacote (HTTP ${_code:-sem resposta}). Verifique o acesso a api.github.com."; return 2 ;;
        esac
    fi

    tar -tzf "${_pkg}" > "${_PKG_DIR}/lista" 2>/dev/null || { _PKG_ERRO="O pacote nao e um tar.gz valido."; return 2; }
    while IFS= read -r _e; do
        if [[ "${_e}" == *..* ]] || [[ ! "${_e}" =~ ^migrabkp/([A-Za-z0-9._-]+/?)*$ ]]; then
            _PKG_ERRO="Pacote com entrada inesperada: ${_e}"; return 2
        fi
    done < "${_PKG_DIR}/lista"
    mkdir -p "${_PKG_DIR}/x" "${_PKG_DIR}/plain"
    tar -xzf "${_pkg}" -C "${_PKG_DIR}/x" --no-same-owner --no-same-permissions 2>/dev/null \
        || { _PKG_ERRO="Falha ao extrair o pacote."; return 2; }
    rm -f -- "${_pkg}"
    [ -s "${_PKG_DIR}/x/migrabkp/SHA256SUMS" ] || { _PKG_ERRO="Pacote incompleto: falta SHA256SUMS"; return 2; }
    [ -s "${_PKG_DIR}/x/migrabkp/VERSION" ] && _PKG_VERSAO=$(head -n1 "${_PKG_DIR}/x/migrabkp/VERSION")

    _n_enc=0
    for _enc in "${_PKG_DIR}"/x/migrabkp/bin/*.enc; do
        [ -f "${_enc}" ] || continue
        _name=$(basename "${_enc}" .enc)
        _MC_PASS="${_key}" openssl enc -aes-256-cbc -md sha256 -d -pass env:_MC_PASS \
            -in "${_enc}" -out "${_PKG_DIR}/plain/${_name}" 2>/dev/null || return 1
        _n_enc=$((_n_enc + 1))
    done
    _n_sum=$(grep -c . "${_PKG_DIR}/x/migrabkp/SHA256SUMS")
    [ "${_n_enc}" -gt 0 ] && [ "${_n_enc}" -eq "${_n_sum}" ] \
        || { _PKG_ERRO="Pacote incompleto: ${_n_enc} scripts cifrados para ${_n_sum} hashes."; return 2; }
    # Com a chave errada o openssl ate pode "decifrar" sem erro; o hash nao confere.
    ( cd "${_PKG_DIR}/plain" && sha256sum -c --status "${_PKG_DIR}/x/migrabkp/SHA256SUMS" ) || return 1
    return 0
}
# <<< PACOTE <<<

# ==============================================================================
# Cores e funcoes de log
# ==============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

OK()      { echo -e "  ${GREEN}[OK]${NC}      $*"; }
ERRO()    { echo -e "  ${RED}[ERRO]${NC}    $*"; ERROS=$((ERROS+1)); }
INFO()    { echo -e "  ${BLUE}[INFO]${NC}    $*"; }
AVISO()   { echo -e "  ${YELLOW}[AVISO]${NC}   $*"; }
SECAO()   { echo -e "\n${BOLD}${BLUE}>>> $* ${NC}"; echo -e "${BLUE}$(printf '=%.0s' {1..60})${NC}"; }
PERGUNTA(){ [ ${SKIP_WIZARD} -ne 0 ] && return; echo -e "\n${BOLD}${CYAN}--- $* ${NC}"; }
CTX_CDB() { echo -e "  ${BOLD}${YELLOW}[CDB ROOT]${NC} $*"; }
CTX_PDB() { echo -e "  ${BOLD}${GREEN}[PDB: $1]${NC} $2"; }

# Exibe owners que serao backupiados e permite adicionar exclusoes extras
# $1 = label (INSTANCE ou PDB name)
# $2 = connection string do sqlplus (ex: "sys/senha@INSTANCE as sysdba")
# $3 = comando de contexto (ex: "ALTER SESSION SET CONTAINER = PDB;" ou vazio)
LISTAR_E_EXCLUIR_OWNERS(){
    local _label="$1"
    local _conn="$2"
    local _ctx="$3"

    echo ""
    echo -e "  ${BOLD}${CYAN}Owners que serao backupiados em [${_label}]:${NC}"

    OWNERS_LIST=$(${ORACLE_HOME}/bin/sqlplus -s "${_conn}" 2>/dev/null <<EOF | grep -v "^Warning:"
set head off pages 0 feedback off linesize 128
${_ctx}
select owner from (
    select distinct owner from sys.dba_tables
    where owner not in (select owner from ${USER_EXPORT}.exclude_owner)
    order by owner
);
exit
EOF
)

    if [ -z "$(echo "${OWNERS_LIST}" | tr -d '[:space:]')" ]; then
        echo -e "  ${YELLOW}  Nenhum owner encontrado (todos estao na lista de exclusao).${NC}"
    else
        echo ""
        echo "${OWNERS_LIST}" | while IFS= read -r owner; do
            owner=$(echo "${owner}" | tr -d '\r' | xargs)
            [ -n "${owner}" ] && echo -e "    ${GREEN}+${NC} ${owner}"
        done
        echo ""
    fi

    echo -n "  Deseja excluir algum owner adicional em [${_label}]? (s/N): "
    read _EXTRA_RESP
    echo ""

    case "${_EXTRA_RESP}" in
        s|S|sim|SIM|Sim)
            echo -n "  Informe os owners separados por virgula: "
            read _EXTRA_OWNERS
            echo ""

            if [ -n "${_EXTRA_OWNERS}" ]; then
                # Monta bloco UNION ALL com os owners informados
                _MERGE_VALS=""
                IFS=',' read -ra _OW_ARR <<< "${_EXTRA_OWNERS}"
                for _ow in "${_OW_ARR[@]}"; do
                    _ow=$(echo "${_ow}" | tr -d ' ' | tr 'a-z' 'A-Z')
                    [ -z "${_ow}" ] && continue
                    if [ -z "${_MERGE_VALS}" ]; then
                        _MERGE_VALS="SELECT '${_ow}' AS owner FROM dual"
                    else
                        _MERGE_VALS="${_MERGE_VALS} UNION ALL SELECT '${_ow}' FROM dual"
                    fi
                done

                ${ORACLE_HOME}/bin/sqlplus -s "${_conn}" 2>/dev/null <<EOF
set head off pages 0 feedback off serveroutput on size 1000000
${_ctx}
MERGE INTO ${USER_EXPORT}.exclude_owner t
USING (${_MERGE_VALS}) s ON (t.owner = s.owner)
WHEN NOT MATCHED THEN INSERT (owner) VALUES (s.owner);
COMMIT;
SELECT '  [OK]    [${_label}] Lista final: '||COUNT(*)||' owners excluidos do backup'
FROM ${USER_EXPORT}.exclude_owner;
exit
EOF
                OK "[${_label}] Exclusoes extras registradas"

                # Exibe lista final de owners que serao backupiados
                echo ""
                echo -e "  ${BOLD}${CYAN}Lista final de owners para backup em [${_label}]:${NC}"
                echo ""
                ${ORACLE_HOME}/bin/sqlplus -s "${_conn}" 2>/dev/null <<EOF | while IFS= read -r owner; do
set head off pages 0 feedback off linesize 128
${_ctx}
select owner from (
    select distinct owner from sys.dba_tables
    where owner not in (select owner from ${USER_EXPORT}.exclude_owner)
    order by owner
);
exit
EOF
                    owner=$(echo "${owner}" | tr -d '\r' | xargs)
                    [ -n "${owner}" ] && echo -e "    ${GREEN}+${NC} ${owner}"
                done
                echo ""
            fi
            ;;
        *)
            INFO "[${_label}] Nenhuma exclusao adicional"
            ;;
    esac
}

# Pergunta com valor padrao - usuario pode pressionar Enter para aceitar
# Em modo SKIP_WIZARD aceita o padrao silenciosamente
# Uso: ask "Texto" "padrao" VAR_DESTINO
ask(){
    local _prompt="$1"
    local _default="$2"
    local _var="$3"
    local _result
    # Modo silencioso: aceita default, EXCETO se for parametro novo (obriga interatividade)
    if [ ${SKIP_WIZARD} -ne 0 ] && [ "${_default}" != "${NOVO_PARAM}" ]; then
        eval "${_var}='${_default}'"
        return
    fi
    if [ "${_default}" = "${NOVO_PARAM}" ]; then
        printf "    %-48s ${BOLD}${YELLOW}[NOVO]${NC}: " "${_prompt}"
        read _result
        # Sem default para novo param - aceita em branco se o usuario quiser
    else
        printf "    %-48s ${BOLD}[%s]${NC}: " "${_prompt}" "${_default}"
        read _result
        [ -z "${_result}" ] && _result="${_default}"
    fi
    eval "${_var}='${_result}'"
}

# Pergunta S/N com valor padrao
# Em modo SKIP_WIZARD aceita o padrao silenciosamente
# Uso: ask_yn "Texto" "S" VAR_DESTINO
ask_yn(){
    local _prompt="$1"
    local _default="$2"
    local _var="$3"
    local _result
    # Modo silencioso: aceita default, EXCETO se for parametro novo
    if [ ${SKIP_WIZARD} -ne 0 ] && [ "${_default}" != "${NOVO_PARAM}" ]; then
        eval "${_var}='${_default}'"
        return
    fi
    if [ "${_default}" = "${NOVO_PARAM}" ]; then
        printf "    %-48s ${BOLD}${YELLOW}[NOVO - S/N]${NC}: " "${_prompt}"
        read _result
        _result=$(echo "${_result}" | tr 'a-z' 'A-Z')
        [ "${_result}" != "S" ] && _result="N"
    else
        printf "    %-48s ${BOLD}[%s]${NC}: " "${_prompt}" "${_default}"
        read _result
        [ -z "${_result}" ] && _result="${_default}"
        _result=$(echo "${_result}" | tr 'a-z' 'A-Z')
        [[ "${_result}" != "S" && "${_result}" != "N" ]] && _result="${_default}"
    fi
    eval "${_var}='${_result}'"
}

# Pergunta com mapeamento automatico do conf existente - APENAS 2 LUGARES para novo param:
#   1. migra.conf (heredoc): export NOVO_VAR=${W_NOVO_VAR}
#   2. Wizard: ask_mapped "Prompt" NOVO_VAR W_NOVO_VAR "default_nova_instalacao"
# Em atualizacao: se NOVO_VAR existia no conf -> usa valor silenciosamente
#                 se era parametro novo -> exibe [NOVO] amarelo e obriga preencher
# Em nova instalacao: usa default_nova_instalacao como sugestao
ask_mapped(){
    local _prompt="$1" _conf_var="$2" _w_var="$3" _default_new="$4"
    local _val _default
    if [ ${MODO_ATUALIZACAO} -eq 1 ]; then
        eval "_val="\${${_conf_var}}""
        [ -n "${_val}" ] && _default="${_val}" || _default="${NOVO_PARAM}"
    else
        _default="${_default_new}"
    fi
    ask "${_prompt}" "${_default}" "${_w_var}"
}

ask_yn_mapped(){
    local _prompt="$1" _conf_var="$2" _w_var="$3" _default_new="$4"
    local _val _default
    if [ ${MODO_ATUALIZACAO} -eq 1 ]; then
        eval "_val="\${${_conf_var}}""
        [ -n "${_val}" ] && _default="${_val}" || _default="${NOVO_PARAM}"
    else
        _default="${_default_new}"
    fi
    ask_yn "${_prompt}" "${_default}" "${_w_var}"
}

# Pergunta senha (sem echo)
# Em modo SKIP_WIZARD usa o valor ja carregado do conf existente
# Uso: ask_secret "Texto" VAR_DESTINO ["default_nova_instalacao"]
ask_secret(){
    local _prompt="$1" _var="$2" _default="${3:-}"
    local _result _cur
    if [ ${SKIP_WIZARD} -ne 0 ]; then
        # Usa o valor que ja foi mapeado do migra.conf existente;
        # se vazio (param novo), aplica o default hardcoded
        eval "_cur=\${${_var}}"
        [ -z "${_cur}" ] && [ -n "${_default}" ] && eval "${_var}='${_default}'"
        return
    fi
    [ -n "${_default}" ] && \
        printf "    %-48s ${BOLD}[***]${NC}: " "${_prompt}" || \
        printf "    %-48s : " "${_prompt}"
    read -s _result
    echo ""
    [ -z "${_result}" ] && _result="${_default}"
    eval "${_var}='${_result}'"
}

# ==============================================================================
# BANNER E VALIDACAO INICIAL
# ==============================================================================
clear
echo -e "${BOLD}"
echo "  ============================================================"
echo "    MigraBKP ${VERSION} - Instalador de Rotina de Backup"
echo "  ============================================================"
echo -e "${NC}"

if [ "$(id -u)" -ne 0 ]; then
    echo -e "  ${RED}[ERRO]${NC} Este script deve ser executado como root."
    exit 1
fi

if [ -z "$1" ]; then
    echo "  Uso: $0 <ORACLE_SID>"
    echo "  Exemplo: $0 orcl"
    exit 1
fi

INSTANCE="$1"

# Salva LD_LIBRARY_PATH original antes de qualquer source de conf.
# O migra.conf antigo exporta LD_LIBRARY_PATH com libs Oracle na frente,
# o que pode fazer o Python3 carregar versoes incompativeis de libssl/libcrypto
# e falhar silenciosamente no parse do JSON do GitHub.
_ORIG_LD="${LD_LIBRARY_PATH:-}"

# ==============================================================================
# CHAVE DO DIA E PACOTE CIFRADO
# Primeiro passo: sem a chave valida o setup encerra antes de alterar qualquer
# coisa no servidor (e antes de ler o migra.conf, que mexe no LD_LIBRARY_PATH).
# ==============================================================================
trap '_pkg_limpa' EXIT

_FALTA=""
for _c in curl openssl tar gzip sha256sum mktemp; do
    command -v "${_c}" >/dev/null 2>&1 || _FALTA="${_FALTA} ${_c}"
done
if [ -n "${_FALTA}" ]; then
    echo -e "  ${RED}[ERRO]${NC} Comandos ausentes:${_FALTA}. Instale-os e execute novamente."
    exit 1
fi

echo -e "  Informe a ${BOLD}chave do dia${NC} (MigraTI/BackupOracle -> Settings -> Secrets and"
echo    "  variables -> Actions -> Variables -> DIST_KEY_TODAY). Ela muda as 21:00 (Brasilia)."
echo ""
printf "    %-48s : " "Chave do dia"
read -rs _DIST_KEY
echo ""
if [ -z "${_DIST_KEY}" ]; then
    echo -e "  ${RED}[ERRO]${NC} Chave nao informada. Instalacao encerrada."
    exit 1
fi
_obter_pacote "${_DIST_KEY}"
_RC=$?
unset _DIST_KEY
case ${_RC} in
    0) ;;
    1) echo -e "  ${RED}[ERRO]${NC} Chave do dia invalida (ou de outro dia). Instalacao encerrada."
       exit 1 ;;
    *) echo -e "  ${RED}[ERRO]${NC} ${_PKG_ERRO}"
       exit 1 ;;
esac
if [ "${_PKG_VERSAO}" != "${VERSION}" ]; then
    echo -e "  ${RED}[ERRO]${NC} Este setup.sh e da versao ${VERSION}, mas o pacote do dia e da ${_PKG_VERSAO}."
    echo    "         Baixe o setup.sh novamente:"
    echo    "         curl -fsSLO https://raw.githubusercontent.com/${GH_OWNER}/${GH_REPO}/main/setup.sh"
    exit 1
fi
OK "Chave valida. Pacote MigraBKP ${_PKG_VERSAO} aberto."
echo ""

# ==============================================================================
# DETECTA INSTALACAO EXISTENTE E CARREGA CONFIGURACOES COMO DEFAULTS
# Suporta dois formatos:
#   Novo: /etc/migra_INSTANCE.conf  (versao 2.13+, por instancia)
#   Legado: /etc/migra.conf         (versao anterior, unico por servidor)
# ==============================================================================
_CONF_LEGADO=0

_carregar_conf(){
    local _src="$1"
    _S1="${INSTANCE}"; _V="${VERSION}"
    set -- "${INSTANCE}"
    . "${_src}" 2>/dev/null || true
    INSTANCE="${_S1}"; VERSION="${_V}"
    # Casos especiais: valores derivados ou com default fixo independente do conf
    W_DIR_DMP_BASE="${DIR_DMP%/${INSTANCE}}"
    W_CDB_EXCLUDE="${CDB_EXCLUDE_PDBS:-PDB\$SEED}"
    W_USER_EXPORT="${USER_EXPORT}"
    W_USER_PASS="${USER_EXPORT_PASSWORD}"
    W_SMTP_PASS="${SMTP_PASS:-}"
    W_RETENCAO_DMP_FULL="${RETENCAO_DMP_FULL:-30}"
    W_EXPDP_IGNORE_ORA="${EXPDP_IGNORE_ORA:-}"
    W_COMPRESS_TOOL="${COMPRESS_TOOL:-GZIP}"
    W_PIGZ_THREADS="${PIGZ_THREADS:-2}"
    W_RETENCAO_RMAN_REMOTO="${RETENCAO_RMAN_REMOTO:-}"
    W_RETENCAO_RMAN_REMOTO2="${RETENCAO_RMAN_REMOTO2:-}"
}

if [ -f /etc/migra_${INSTANCE}.conf ]; then
    # ── Formato novo (2.13+) ──────────────────────────────────────────────────
    INFO "Instalacao existente detectada (/etc/migra_${INSTANCE}.conf)"
    _carregar_conf /etc/migra_${INSTANCE}.conf
    MODO_ATUALIZACAO=1

elif [ -f /etc/migra.conf ]; then
    # ── Formato legado (pre-2.13) ─────────────────────────────────────────────
    # Pode existir em qualquer servidor que usava a versao anterior,
    # inclusive em servidores que terao duas instancias: o conf legado
    # serve como base de defaults comuns (ORACLE_HOME, diretorios, etc.)
    AVISO "Instalacao no formato LEGADO detectada (/etc/migra.conf)"
    AVISO "Os parametros existentes serao mantidos e migrados para o novo formato."
    echo -e "  ${YELLOW}  Novo arquivo: conf/migra_${INSTANCE}.conf${NC}"
    echo ""
    _carregar_conf /etc/migra.conf
    MODO_ATUALIZACAO=1
    _CONF_LEGADO=1

else
    # ── Nova instalacao ───────────────────────────────────────────────────────
    W_CDB_EXCLUDE='PDB$SEED'
    MODO_ATUALIZACAO=0
fi

# ==============================================================================
# DIRETORIO RAIZ E INSTALACAO DOS SCRIPTS (do pacote ja decifrado)
# ==============================================================================
echo ""
echo -e "${BOLD}${BLUE}"
echo "  ============================================================"
echo "   INSTALACAO DOS SCRIPTS MigraBKP ${VERSION}"
echo "  ============================================================"
echo -e "${NC}"

# Default do diretorio raiz: tenta detectar pela instalacao existente
if [ ${MODO_ATUALIZACAO} -eq 1 ]; then
    # Infere a raiz a partir do symlink /etc/migra_INSTANCE.conf -> <RAIZ>/conf/migra_INSTANCE.conf
    _LINK_TARGET=$(readlink /etc/migra_${INSTANCE}.conf 2>/dev/null)
    if [ -n "${_LINK_TARGET}" ]; then
        _RAIZ_DEFAULT=$(dirname "$(dirname "${_LINK_TARGET}")")
    else
        # Formato legado: ORACLE_BASE vem do conf carregado; W_ORACLE_BASE ainda nao foi preenchido
        _RAIZ_DEFAULT="${ORACLE_BASE:-${W_ORACLE_BASE:-/u01/app/oracle}}/MigraTI/MigraBKP"
    fi
else
    _OB="${ORACLE_BASE:-/u01/app/oracle}"
    _RAIZ_DEFAULT="${_OB}/MigraTI/MigraBKP"
fi

printf "    %-48s ${BOLD}[%s]${NC}: " "Diretorio raiz da instalacao" "${_RAIZ_DEFAULT}"
read _RAIZ_INPUT
[ -z "${_RAIZ_INPUT}" ] && _RAIZ_INPUT="${_RAIZ_DEFAULT}"
W_DIR_RAIZ="${_RAIZ_INPUT}"
INSTALL_DIR="${W_DIR_RAIZ}/bin"
CONF_DIR="${W_DIR_RAIZ}/conf"
mkdir -p "${INSTALL_DIR}" "${CONF_DIR}"

_SCRIPT_LIST=$(cd "${_PKG_DIR}/plain" && ls -1 *.sh 2>/dev/null)
if [ -z "${_SCRIPT_LIST}" ]; then
    ERRO "Nenhum script .sh no pacote do dia"
    exit 1
fi
_TOTAL=$(echo "${_SCRIPT_LIST}" | wc -l | tr -d ' ')
_TOTAL=$((_TOTAL + 1))   # + o proprio setup.sh
_COUNT=0
_FALHAS=0

# Aviso de sobrescrita (relevante em modo atualizacao)
if [ -d "${INSTALL_DIR}" ] && ls "${INSTALL_DIR}"/*.sh >/dev/null 2>&1; then
    echo ""
    echo -e "  ${YELLOW}[AVISO]   Arquivos .sh existentes em ${INSTALL_DIR} serao SOBRESCRITOS:${NC}"
    ls "${INSTALL_DIR}"/*.sh 2>/dev/null | while read f; do echo "            $(basename $f)"; done
    echo ""
    echo -n "  Confirma a sobrescrita? [S/n]: "
    read _CONF_OVER
    echo ""
    case "${_CONF_OVER}" in
        n|N|nao|NAO|Nao)
            echo -e "  ${YELLOW}Instalacao cancelada pelo usuario.${NC}"
            exit 0
            ;;
        *)
            INFO "Prosseguindo com a atualizacao dos scripts..."
            ;;
    esac
fi

for _SCRIPT in ${_SCRIPT_LIST}; do
    _COUNT=$((_COUNT + 1))
    if cp -f -- "${_PKG_DIR}/plain/${_SCRIPT}" "${INSTALL_DIR}/${_SCRIPT}" && [ -s "${INSTALL_DIR}/${_SCRIPT}" ]; then
        OK "[${_COUNT}/${_TOTAL}] ${_SCRIPT}"
    else
        ERRO "[${_COUNT}/${_TOTAL}] ${_SCRIPT} - falha ao copiar"
        _FALHAS=$((_FALHAS + 1))
    fi
done

# setup.sh nao vem no pacote (e publico): copia o proprio arquivo em execucao,
# exceto quando ele ja e o de ${INSTALL_DIR} (nao substitui a si mesmo).
_COUNT=$((_COUNT + 1))
_SCRIPT_ATUAL=$(readlink -f "$0" 2>/dev/null || echo "$0")
_SCRIPT_DEST=$(readlink -f "${INSTALL_DIR}/setup.sh" 2>/dev/null || echo "${INSTALL_DIR}/setup.sh")
if [ "${_SCRIPT_ATUAL}" = "${_SCRIPT_DEST}" ]; then
    INFO "[${_COUNT}/${_TOTAL}] setup.sh - ignorado (nao substitui a si mesmo)"
elif cp -f -- "$0" "${INSTALL_DIR}/setup.sh" 2>/dev/null; then
    OK "[${_COUNT}/${_TOTAL}] setup.sh"
else
    ERRO "[${_COUNT}/${_TOTAL}] setup.sh - falha ao copiar"
    _FALHAS=$((_FALHAS + 1))
fi

if [ ${_FALHAS} -gt 0 ]; then
    ERRO "${_FALHAS} script(s) nao puderam ser copiados para ${INSTALL_DIR}."
    exit 1
fi

OK "Todos os ${_TOTAL} scripts instalados em ${INSTALL_DIR}"
_pkg_limpa
_PKG_DIR=""

# ==============================================================================
# MODO ATUALIZACAO: pergunta se mantem configuracoes existentes
# ==============================================================================
if [ ${MODO_ATUALIZACAO} -eq 1 ]; then
    echo ""
    echo -e "  ${BOLD}${YELLOW}Instalacao existente detectada para: ${INSTANCE}${NC}"
    echo -e "  ${YELLOW}Scripts atualizados para a versao ${VERSION}.${NC}"
    echo ""
    echo -n "  Manter todas as configuracoes atuais e pular o wizard? [S/n]: "
    read _MANTER
    echo ""
    case "${_MANTER}" in
        n|N|nao|NAO|Nao)
            INFO "Modo reconfiguracao - wizard sera exibido com valores atuais como padrao"
            echo ""
            echo -e "  ${BOLD}${CYAN}Configuracao atual (sera usada como padrao no wizard):${NC}"
            echo -e "  ${CYAN}$(printf '=%.0s' {1..58})${NC}"
            echo ""
            echo -e "  ${BOLD}Oracle${NC}"
            echo "    ORACLE_BASE    : ${ORACLE_BASE}"
            echo "    ORACLE_HOME    : ${ORACLE_HOME}"
            echo "    Oracle SID     : ${INSTANCE}"
            echo "    Dir instalacao : $(dirname ${INSTALL_DIR})"
            echo ""
            echo -e "  ${BOLD}CDB${NC}"
            echo "    IS_CDB         : ${IS_CDB:-(novo)}"
            [ "${IS_CDB}" = "S" ] && echo "    PDBs ignorados : ${W_CDB_EXCLUDE}"
            echo ""
            echo -e "  ${BOLD}Backup Logico${NC}"
            echo "    Usuario        : ${USER_EXPORT}"
            echo "    DIRECTORY      : ${DIRECTORY_ORACLE:-(novo)}"
            echo "    Dir base DMP   : ${W_DIR_DMP_BASE}"
            echo "    Dir log geral  : ${DIR_LOG_GERAL:-(novo)}"
            echo "    Retencao dumps : ${RETENCAO_DMP:-(novo)} dias"
            echo "    Retencao logs  : ${RETENCAO_LOG:-(novo)} dias"
            echo "    expdp FULL     : ${EXPDP_FULL:-(novo)}"
            echo ""
            echo -e "  ${BOLD}RMAN${NC}"
            echo "    Configurado    : ${RMAN:-(novo)}"
            [ "${RMAN}" = "S" ] && echo "    Retencao       : ${RETENCAO_RMAN:-(novo)} dias"
            [ "${RMAN}" = "S" ] && echo "    Delete Input   : ${RMAN_ARCH_DELETE_INPUT:-(novo)}"
            [ "${RMAN_ARCH_DELETE_INPUT}" = "N" ] && echo "    Ret. archives  : ${RETENTION_DEST:-(novo)} dias"
            echo ""
            echo -e "  ${BOLD}Copia Remota${NC}"
            echo "    Storage prim.  : ${REMOTE_MODE:-(novo)}"
            [ "${REMOTE_MODE}" = "S" ] && echo "    Ponto montagem : ${REMOTE_STRING:-(novo)}"
            [ "${REMOTE_MODE}" = "S" ] && echo "    2o storage     : ${REMOTE_EXTRA:-(novo)}"
            echo ""
            echo -e "  ${BOLD}Monitoramento${NC}"
            echo "    Zabbix         : ${TITAN:-(novo)}"
            echo ""
            echo -e "  ${BOLD}E-mail${NC}"
            echo "    Habilitado     : ${EMAIL:-(novo)}"
            [ "${EMAIL}" = "S" ] && echo "    Destinatario   : ${EMAIL_AVISO}"
            echo ""
            echo -e "  ${CYAN}$(printf '=%.0s' {1..58})${NC}"
            echo ""
            echo -n "  Pressione ENTER para iniciar o wizard de reconfiguracao..."
            read _DUMMY
            echo ""
            ;;
        *)
            INFO "Mantendo configuracoes - wizard sera ignorado (ENTER automatico em tudo)"
            SKIP_WIZARD=1
            ;;
    esac
fi

# ==============================================================================
# AVISO PRE-REQUISITO: TNS  (ignorado em modo atualizacao)
# ==============================================================================
if [ ${SKIP_WIZARD} -eq 0 ]; then
    echo -e "${BOLD}${YELLOW}"
    echo "  ============================================================"
    echo "   PRE-REQUISITO: verifique o TNS antes de prosseguir"
    echo "  ============================================================"
    echo -e "${NC}"
    echo "  O MigraBKP conecta ao banco via TNS em varias etapas."
    echo "  Certifique-se de que o tnsnames.ora possui entradas corretas para:"
    echo ""
    echo -e "    ${BOLD}Non-CDB${NC}  -> entrada para a instancia: ${BOLD}${INSTANCE}${NC}"
    echo -e "    ${BOLD}CDB${NC}      -> entrada para o CDB root + uma entrada por PDB"
    echo "             com o nome exato como aparece em v\$pdbs"
    echo ""
    echo "  Valide com: tnsping ${INSTANCE}"
    echo ""
    echo -n "  Confirma que o TNS esta correto? [s/N]: "
    read TNS_OK
    echo ""
    case "${TNS_OK}" in
        s|S|sim|SIM|Sim) OK "TNS confirmado - iniciando configuracao" ;;
        *)
            echo -e "  ${YELLOW}Instalacao cancelada. Configure o tnsnames.ora e execute novamente.${NC}"
            echo ""
            echo "  Arquivo: \${ORACLE_HOME}/network/admin/tnsnames.ora"
            exit 0
            ;;
    esac
fi

# ==============================================================================
# WIZARD DE CONFIGURACAO  (silencioso em modo atualizacao: usa defaults do conf)
if [ ${SKIP_WIZARD} -eq 0 ]; then
    echo ""
    echo -e "${BOLD}${BLUE}"
    echo "  ============================================================"
    echo "   CONFIGURACAO DO AMBIENTE"
    echo "   Pressione ENTER para aceitar o valor entre colchetes"
    echo "  ============================================================"
    echo -e "${NC}"
fi

# ------------------------------------------------------------------------------
PERGUNTA "1/8 - Ambiente Oracle"
# ------------------------------------------------------------------------------
ask_mapped "Diretorio base Oracle (ORACLE_BASE)"  ORACLE_BASE  W_ORACLE_BASE  "/u01/app/oracle"
ask_mapped "Oracle Home (caminho completo)"       ORACLE_HOME  W_ORACLE_HOME  "${W_ORACLE_BASE}/product/19.0.0/dbhome_1"

# Diretorios de log/tmp derivados do diretorio raiz escolhido no download
W_DIR_LOG="${W_DIR_RAIZ}/log"
W_DIR_TMP="${W_DIR_RAIZ}/tmp"

# ------------------------------------------------------------------------------
PERGUNTA "2/8 - CDB (Container Database)"
# ------------------------------------------------------------------------------
ask_yn_mapped "Banco e um CDB (Container Database)?"  IS_CDB  W_IS_CDB  "N"
if [ "${W_IS_CDB}" = "S" ]; then
    ask "PDBs a ignorar (separados por espaco)" "${W_CDB_EXCLUDE:-PDB\$SEED}"           W_CDB_EXCLUDE
else
    W_CDB_EXCLUDE='PDB$SEED'
fi

# Detecta threads do servidor para sugestao do pigz (60% do total, minimo 1)
_CPU_THREADS=$(nproc 2>/dev/null || grep -c "^processor" /proc/cpuinfo 2>/dev/null || echo 2)
_PIGZ_SUGG=$(( _CPU_THREADS * 60 / 100 ))
[ "${_PIGZ_SUGG}" -lt 1 ] && _PIGZ_SUGG=1

# ------------------------------------------------------------------------------
PERGUNTA "3/8 - Backup Logico (expdp)"
# ------------------------------------------------------------------------------
# Default do usuario reflete o modo CDB/Non-CDB (update usa USER_EXPORT do conf automaticamente)
[ "${W_IS_CDB}" = "S" ] && _USER_DEFAULT="C##migrabkp" || _USER_DEFAULT="migrabkp"
if [ ${SKIP_WIZARD} -eq 0 ] && [ "${W_IS_CDB}" = "S" ]; then
    echo -e "    ${YELLOW}Atencao: em modo CDB use prefixo C## (ex: C##migrabkp)${NC}"
fi
ask_mapped "Usuario Oracle do backup"             USER_EXPORT       W_USER_EXPORT  "${_USER_DEFAULT}"
ask_secret "Senha do usuario"                                                          W_USER_PASS
ask_mapped "Oracle DIRECTORY object"              DIRECTORY_ORACLE  W_DIRECTORY    "MIGRA"
ask        "Diretorio base de backup"             "${W_DIR_DMP_BASE:-/backup}"         W_DIR_DMP_BASE
ask_mapped "Diretorio dos logs gerais de execucao" DIR_LOG_GERAL   W_DIR_LOG_GERAL  "/var/log/backup"
ask_mapped "Tamanho maximo por arquivo dump"      FILESIZE          W_FILESIZE     "10000M"
W_FILESIZE="$(echo "${W_FILESIZE}" | sed 's/[Mm]*$//')M"
ask_yn_mapped "Banco em ingles? (N = banco em portugues)" ENGLISH   W_ENGLISH      "S"
ask_mapped "Retencao dos dumps OWNER (dias)"      RETENCAO_DMP      W_RETENCAO_DMP "5"
ask_mapped "Retencao dos dumps FULL (dias)"       RETENCAO_DMP_FULL W_RETENCAO_DMP_FULL "30"
ask_mapped "Retencao dos logs de execucao (dias)" RETENCAO_LOG      W_RETENCAO_LOG "30"
ask_yn_mapped "Configurar expdp FULL semanal?"    EXPDP_FULL        W_EXPDP_FULL   "S"
ask_mapped    "Flashback expdp (SCN/TIME/NONE)"   EXPDP_FLASHBACK   W_EXPDP_FLASHBACK "SCN"
ask_mapped    "ORA- codes a ignorar no expdp (ex: ORA-31693 ORA-04063, vazio=nenhum)" EXPDP_IGNORE_ORA W_EXPDP_IGNORE_ORA ""
ask_mapped    "Ferramenta de compressao dos dumps (GZIP/PIGZ)" COMPRESS_TOOL W_COMPRESS_TOOL "GZIP"
if [ "${W_COMPRESS_TOOL}" = "PIGZ" ]; then
    ask_mapped "Threads do pigz (servidor tem ${_CPU_THREADS} threads, sugestao: ${_PIGZ_SUGG})" PIGZ_THREADS W_PIGZ_THREADS "${_PIGZ_SUGG}"
else
    W_PIGZ_THREADS="${PIGZ_THREADS:-${_PIGZ_SUGG}}"
fi
if [ ${SKIP_WIZARD} -eq 0 ] && [ "${W_EXPDP_FLASHBACK}" = "NONE" ]; then
    echo -e "    ${YELLOW}AVISO: NONE desabilita consistencia - dumps podem ter dados corrompidos.${NC}"
fi

# ------------------------------------------------------------------------------
PERGUNTA "4/8 - RMAN"
# ------------------------------------------------------------------------------
ask_yn_mapped "Configurar backup RMAN?"              RMAN                   W_RMAN              "S"
if [ "${W_RMAN}" = "S" ]; then
    ask_mapped    "Retencao RMAN - recovery window (dias)"  RETENCAO_RMAN      W_RETENCAO_RMAN     "7"
    ask_yn_mapped "Comprimir backups RMAN? (S=compressed backupset)" RMAN_COMPRESS W_RMAN_COMPRESS "S"
    ask_yn_mapped "Apagar archives apos backup RMAN ARCH? (S=DELETE INPUT)" RMAN_ARCH_DELETE_INPUT W_RMAN_DELETE_INPUT "S"
    if [ "${W_RMAN_DELETE_INPUT}" = "N" ]; then
        echo -e "    ${YELLOW}Archives serao mantidos no disco e removidos por retencao apos backup.${NC}"
        ask_mapped "Retencao dos archives no disco apos backup (dias)" RETENTION_DEST W_RETENTION_DEST "5"
    fi
fi

# ------------------------------------------------------------------------------
PERGUNTA "5/8 - Backup Fisico (archives)"
# ------------------------------------------------------------------------------
ask_yn_mapped "Configurar backup fisico de archives?"  FISICO          W_FISICO          "N"
if [ "${W_FISICO}" = "S" ]; then
    ask_mapped    "Retencao archives na origem (dias)"  RETENTION_ORI   W_RETENTION_ORI   "3"
    ask_mapped    "Retencao archives no destino (dias)" RETENTION_DEST  W_RETENTION_DEST  "5"
    ask_yn_mapped "Compactar archives na origem apos copia?" COMPACT_ORIGEM W_COMPACT_ORIGEM "S"
else
    W_RETENTION_ORI="${RETENTION_ORI:-3}"
    W_RETENTION_DEST="${RETENTION_DEST:-5}"
    W_COMPACT_ORIGEM="${COMPACT_ORIGEM:-S}"
fi

# ------------------------------------------------------------------------------
PERGUNTA "6/8 - Copia Remota"
# ------------------------------------------------------------------------------
ask_yn_mapped "Configurar copia remota (storage primario)?" REMOTE_MODE        W_REMOTE_MODE      "S"
if [ "${W_REMOTE_MODE}" = "S" ]; then
    ask_mapped    "Ponto de montagem do storage"        REMOTE_STRING      W_REMOTE_STRING    "/mnt/remoto"
    ask_mapped    "Subdiretorio dentro do ponto (vazio = raiz)" PATH_REMOTO W_PATH_REMOTO     ""
    ask_mapped    "Retencao logico no storage remoto (dias)"  RETENCAO_DMP_REMOTO W_RETENCAO_REMOTO "7"
    if [ "${W_RMAN}" = "S" ]; then
        ask_mapped "Retencao RMAN no storage remoto (dias)"    RETENCAO_RMAN_REMOTO W_RETENCAO_RMAN_REMOTO "${W_RETENCAO_REMOTO}"
    else
        W_RETENCAO_RMAN_REMOTO="${RETENCAO_RMAN_REMOTO:-${W_RETENCAO_REMOTO}}"
    fi

    ask_yn_mapped "Configurar segundo storage (copia extra)?"   REMOTE_EXTRA W_REMOTE_EXTRA   "N"
    if [ "${W_REMOTE_EXTRA}" = "S" ]; then
        ask_mapped "Ponto de montagem do 2o storage"    REMOTE_STRING2      W_REMOTE_STRING2  "/mnt/remoto2"
        ask_mapped "Subdiretorio no 2o storage (vazio = raiz)" PATH_REMOTO2 W_PATH_REMOTO2    ""
        ask_mapped "Retencao logico no 2o storage (dias)"      RETENCAO_DMP_REMOTO2 W_RETENCAO_REMOTO2 "3"
        if [ "${W_RMAN}" = "S" ]; then
            ask_mapped "Retencao RMAN no 2o storage (dias)"    RETENCAO_RMAN_REMOTO2 W_RETENCAO_RMAN_REMOTO2 "${W_RETENCAO_REMOTO2}"
        else
            W_RETENCAO_RMAN_REMOTO2="${RETENCAO_RMAN_REMOTO2:-${W_RETENCAO_REMOTO2}}"
        fi
    fi
else
    W_REMOTE_EXTRA="${REMOTE_EXTRA:-N}"
    W_RETENCAO_REMOTO="${RETENCAO_DMP_REMOTO:-7}"
    W_RETENCAO_REMOTO2="${RETENCAO_DMP_REMOTO2:-3}"
    W_RETENCAO_RMAN_REMOTO="${RETENCAO_RMAN_REMOTO:-${W_RETENCAO_REMOTO}}"
    W_RETENCAO_RMAN_REMOTO2="${RETENCAO_RMAN_REMOTO2:-${W_RETENCAO_REMOTO2}}"
fi

# ------------------------------------------------------------------------------
PERGUNTA "7/8 - Monitoramento Zabbix"
# ------------------------------------------------------------------------------
ask_yn_mapped "Monitorado via Zabbix?"               TITAN    W_TITAN       "S"
if [ "${W_TITAN}" = "S" ]; then
    ask_mapped    "Diretorio do zabbix_sender"         PATH_TITAN W_PATH_TITAN "/usr/bin/"
    ask_mapped    "Arquivo de config do agente Zabbix" T_CONF     W_T_CONF     "/etc/zabbix/zabbix_agentd.conf"
    ask_mapped    "IP do Zabbix Server (vazio = usar agentd.conf)" T_IP W_T_IP ""
    ask_mapped    "Hostname cadastrado no Zabbix"      T_Host     W_T_HOST     ""
fi

# ------------------------------------------------------------------------------
PERGUNTA "8/9 - E-mail"
# ------------------------------------------------------------------------------
ask_yn_mapped "Enviar e-mail ao fim do backup?"      EMAIL        W_EMAIL        "N"
if [ "${W_EMAIL}" = "S" ]; then
    ask_mapped    "Endereco de destino do e-mail"      EMAIL_AVISO  W_EMAIL_AVISO  ""
    ask_mapped    "Servidor SMTP"                      SMTP_HOST    W_SMTP_HOST    "smtp.terra.com.br"
    ask_mapped    "Porta SMTP (587=STARTTLS / 465=SSL)" SMTP_PORT   W_SMTP_PORT    "587"
    ask_mapped    "Remetente (From)"                   SMTP_FROM    W_SMTP_FROM    "migrati@terra.com.br"
    ask_mapped    "Usuario SMTP"                           SMTP_USER  W_SMTP_USER    "migrati@terra.com.br"
    ask_secret    "Senha SMTP"                                       W_SMTP_PASS    "MigraMail#20205"
else
    W_EMAIL_AVISO="${EMAIL_AVISO:-}"
    W_SMTP_HOST="${SMTP_HOST:-smtp.terra.com.br}"
    W_SMTP_PORT="${SMTP_PORT:-587}"
    W_SMTP_FROM="${SMTP_FROM:-migrati@terra.com.br}"
    W_SMTP_USER="${SMTP_USER:-}"
fi

# ------------------------------------------------------------------------------
PERGUNTA "9/9 - Checklist Mensal"
# ------------------------------------------------------------------------------
ask_yn_mapped "Habilitar checklist mensal?"               CHECKLIST                W_CHECKLIST      "S"
if [ "${W_CHECKLIST}" = "S" ]; then
    ask_mapped    "Nome do cliente (cabecalho relatorio)"  CLIENT_NAME              W_CLIENT_NAME    ""
    ask_mapped    "Limite de uso de disco para alerta (%)" CHECKLIST_DISK_THRESHOLD W_CHECKLIST_DISK "80"
    ask_mapped    "Limite de uso de tablespace (%)"        CHECKLIST_TS_THRESHOLD   W_CHECKLIST_TS   "80"
else
    W_CLIENT_NAME="${CLIENT_NAME:-}"
    W_CHECKLIST_DISK="${CHECKLIST_DISK_THRESHOLD:-80}"
    W_CHECKLIST_TS="${CHECKLIST_TS_THRESHOLD:-80}"
fi
W_EMAIL_CHECKLIST="suporte@migrati.com.br"

# ==============================================================================
# RESUMO DA CONFIGURACAO
# ==============================================================================
echo ""
echo -e "${BOLD}${BLUE}"
echo "  ============================================================"
echo "   RESUMO DA CONFIGURACAO"
echo "  ============================================================"
echo -e "${NC}"

echo -e "  ${BOLD}Oracle${NC}"
echo "    ORACLE_BASE       : ${W_ORACLE_BASE}"
echo "    ORACLE_HOME       : ${W_ORACLE_HOME}"
echo "    ORACLE_SID        : ${INSTANCE}"
echo "    Dir instalacao    : ${W_DIR_RAIZ}"
echo ""
echo -e "  ${BOLD}CDB${NC}"
echo "    IS_CDB            : ${W_IS_CDB}"
[ "${W_IS_CDB}" = "S" ] && echo "    PDBs ignorados    : ${W_CDB_EXCLUDE}"
echo ""
echo -e "  ${BOLD}Backup Logico (expdp)${NC}"
echo "    Usuario           : ${W_USER_EXPORT}"
echo "    DIRECTORY Oracle  : ${W_DIRECTORY}"
echo "    Dir base backup   : ${W_DIR_DMP_BASE}/${INSTANCE}"
echo "    Dir logs gerais   : ${W_DIR_LOG_GERAL}"
echo "    Retencao dumps OWNER: ${W_RETENCAO_DMP} dias"
echo "    Retencao dumps FULL : ${W_RETENCAO_DMP_FULL} dias"
echo "    expdp FULL semanal: ${W_EXPDP_FULL}"
echo "    Compressao dumps  : ${W_COMPRESS_TOOL}"
[ "${W_COMPRESS_TOOL}" = "PIGZ" ] && echo "    Threads pigz      : ${W_PIGZ_THREADS} (de ${_CPU_THREADS} disponiveis)"
echo ""
echo -e "  ${BOLD}RMAN${NC}"
echo "    Configurado       : ${W_RMAN}"
[ "${W_RMAN}" = "S" ] && echo "    Retencao RMAN     : ${W_RETENCAO_RMAN} dias"
[ "${W_RMAN}" = "S" ] && echo "    Delete Input ARCH : ${W_RMAN_DELETE_INPUT}"
[ "${W_RMAN}" = "S" ] && [ "${W_RMAN_DELETE_INPUT}" = "N" ] && echo "    Retencao archives : ${W_RETENTION_DEST} dias"
echo ""
echo -e "  ${BOLD}Backup Fisico${NC}"
echo "    Configurado       : ${W_FISICO}"
echo ""
echo -e "  ${BOLD}Copia Remota${NC}"
echo "    Storage primario  : ${W_REMOTE_MODE}"
[ "${W_REMOTE_MODE}" = "S" ] && echo "    Ponto de montagem : ${W_REMOTE_STRING}"
[ "${W_REMOTE_MODE}" = "S" ] && echo "    Retencao logico   : ${W_RETENCAO_REMOTO} dias"
[ "${W_REMOTE_MODE}" = "S" ] && [ "${W_RMAN}" = "S" ] && echo "    Retencao RMAN     : ${W_RETENCAO_RMAN_REMOTO} dias"
[ "${W_REMOTE_MODE}" = "S" ] && echo "    Segundo storage   : ${W_REMOTE_EXTRA}"
[ "${W_REMOTE_MODE}" = "S" ] && [ "${W_REMOTE_EXTRA}" = "S" ] && echo "    Retencao logico 2 : ${W_RETENCAO_REMOTO2} dias"
[ "${W_REMOTE_MODE}" = "S" ] && [ "${W_REMOTE_EXTRA}" = "S" ] && [ "${W_RMAN}" = "S" ] && echo "    Retencao RMAN 2   : ${W_RETENCAO_RMAN_REMOTO2} dias"
echo ""
echo -e "  ${BOLD}Monitoramento${NC}"
echo "    Zabbix            : ${W_TITAN}"
echo ""
echo -e "  ${BOLD}E-mail${NC}"
echo "    Habilitado        : ${W_EMAIL}"
[ "${W_EMAIL}" = "S" ] && echo "    Destinatario      : ${W_EMAIL_AVISO}"
[ "${W_EMAIL}" = "S" ] && echo "    Servidor SMTP     : ${W_SMTP_HOST}:${W_SMTP_PORT}"
[ "${W_EMAIL}" = "S" ] && echo "    Remetente         : ${W_SMTP_FROM}"
echo ""
echo -e "  ${BOLD}Checklist Mensal${NC}"
echo "    Habilitado        : ${W_CHECKLIST}"
[ "${W_CHECKLIST}" = "S" ] && echo "    Cliente           : ${W_CLIENT_NAME}"
[ "${W_CHECKLIST}" = "S" ] && echo "    E-mail checklist  : ${W_EMAIL_CHECKLIST}"
[ "${W_CHECKLIST}" = "S" ] && echo "    Limite disco      : ${W_CHECKLIST_DISK}%"
[ "${W_CHECKLIST}" = "S" ] && echo "    Limite tablespace : ${W_CHECKLIST_TS}%"
echo ""

echo -n "  Confirma e gera o migra.conf com as opcoes acima? [s/N]: "
read CONF_OK
echo ""
case "${CONF_OK}" in
    s|S|sim|SIM|Sim) OK "Configuracao confirmada - gerando migra.conf" ;;
    *)
        echo -e "  ${YELLOW}Instalacao cancelada. Execute novamente para reconfigurar.${NC}"
        exit 0
        ;;
esac


# ==============================================================================
# GERA migra.conf
# ==============================================================================
[ "${W_RMAN}" = "S" ]        && _RETENCAO_RMAN="${W_RETENCAO_RMAN}"      || _RETENCAO_RMAN=7
[ "${W_RMAN}" = "S" ]        && _RMAN_DELETE="${W_RMAN_DELETE_INPUT}"    || _RMAN_DELETE=S
[ "${W_RMAN}" = "S" ]        && _RMAN_COMPRESS="${W_RMAN_COMPRESS}"      || _RMAN_COMPRESS=S
[ "${W_REMOTE_MODE}" = "S" ] && _REMOTE_STR="${W_REMOTE_STRING}"         || _REMOTE_STR=/mnt/remoto
[ "${W_REMOTE_MODE}" = "S" ] && _PATH_REM="${W_PATH_REMOTO}"             || _PATH_REM=
[ "${W_REMOTE_MODE}" = "S" ] && _RET_REM="${W_RETENCAO_REMOTO}"          || _RET_REM=7
[ "${W_REMOTE_EXTRA}" = "S" ] && _REMOTE_STR2="${W_REMOTE_STRING2}"      || _REMOTE_STR2=/mnt/remoto2
[ "${W_REMOTE_EXTRA}" = "S" ] && _PATH_REM2="${W_PATH_REMOTO2}"          || _PATH_REM2=
[ "${W_REMOTE_EXTRA}" = "S" ] && _RET_REM2="${W_RETENCAO_REMOTO2}"       || _RET_REM2=3
_RET_RMAN_REM="${W_RETENCAO_RMAN_REMOTO:-${_RET_REM}}"
_RET_RMAN_REM2="${W_RETENCAO_RMAN_REMOTO2:-${_RET_REM2}}"
[ "${W_TITAN}" = "S" ]        && _PATH_TITAN="${W_PATH_TITAN}"           || _PATH_TITAN=/usr/bin/
[ "${W_TITAN}" = "S" ]        && _T_CONF="${W_T_CONF}"                   || _T_CONF=/etc/zabbix/zabbix_agentd.conf
[ "${W_TITAN}" = "S" ]        && _T_IP="${W_T_IP}"                       || _T_IP=
[ "${W_TITAN}" = "S" ]        && _T_HOST="${W_T_HOST}"                   || _T_HOST=
[ "${W_EMAIL}" = "S" ]        && _EMAIL_AVISO="${W_EMAIL_AVISO}"         || _EMAIL_AVISO=
[ "${W_EMAIL}" = "S" ]        && _SMTP_HOST="${W_SMTP_HOST}"             || _SMTP_HOST=smtp.terra.com.br
[ "${W_EMAIL}" = "S" ]        && _SMTP_PORT="${W_SMTP_PORT}"             || _SMTP_PORT=587
[ "${W_EMAIL}" = "S" ]        && _SMTP_FROM="${W_SMTP_FROM}"             || _SMTP_FROM=migrati@terra.com.br
[ "${W_EMAIL}" = "S" ]        && _SMTP_USER="${W_SMTP_USER}"             || _SMTP_USER=
[ "${W_EMAIL}" = "S" ]        && _SMTP_PASS="${W_SMTP_PASS}"             || _SMTP_PASS=

cat > "${CONF_DIR}/migra_${INSTANCE}.conf" << MIGRA_EOF
# ==============================================================================
# migra.conf - Arquivo de configuracao central do MigraBKP
# Versao: ${VERSION}
# Gerado pelo setup.sh em: $(date '+%d/%m/%Y %T')
# Instancia configurada: ${INSTANCE}
# ==============================================================================


# ==============================================================================
# SECAO 1 - ORACLE: ambiente e binarios
# ==============================================================================

export INSTANCE=\$1
export ORACLE_SID=\$1                              # Preserva o case exato — deve bater com /etc/oratab
export TIPO=\$(echo \$2 | tr 'a-z' 'A-Z')          # Normaliza tipo para maiusculo

export INSTALL_DIR=${INSTALL_DIR}
export ORACLE_BASE=${W_ORACLE_BASE}
export ORACLE_HOME=${W_ORACLE_HOME}
export ORACLE_OWNER=oracle
export ORACLE_TERM=xterm
export THREADS_FLAG=native
export ORACLE_HOME_LISTNER=\${ORACLE_HOME}
export TNS_ADMIN=\${ORACLE_HOME}/network/admin

export LD_LIBRARY_PATH=\${ORACLE_HOME}/lib:\${LD_LIBRARY_PATH}
export PATH=\${PATH}:\${HOME}/bin:\${ORACLE_HOME}/bin
export EDITOR=vi


# ==============================================================================
# SECAO 2 - BACKUP LOGICO (expdp): usuario, diretorios e retencao
# ==============================================================================

export USER_EXPORT=${W_USER_EXPORT}
export USER_EXPORT_PASSWORD=${W_USER_PASS}
export DIRECTORY_ORACLE=${W_DIRECTORY}
export FILESIZE=${W_FILESIZE}
export ENGLISH=${W_ENGLISH}

export DIR_DMP=${W_DIR_DMP_BASE}/\${INSTANCE}
export DIR_LOG=${W_DIR_LOG}
export DIR_TMP=${W_DIR_TMP}
export DIR_LOG_GERAL=${W_DIR_LOG_GERAL}

export ARQ_LOG_PROCESSO=\${DIR_TMP}/Export_processo.log
export ARQ_LOG_GERAL=\${DIR_LOG_GERAL}/\${TIPO}_\${INSTANCE}.Geral.log
export ARQ_OWNER=/usr/tmp/Lista_owner_\${INSTANCE}.tab
export SCN_ATUAL=/usr/tmp/scn_\${INSTANCE}.txt

export RETENCAO_DMP=${W_RETENCAO_DMP}
export RETENCAO_DMP_FULL=${W_RETENCAO_DMP_FULL}
export RETENCAO_LOG=${W_RETENCAO_LOG}
export EXPDP_FULL=${W_EXPDP_FULL}
# Modo de consistencia do expdp: SCN=FLASHBACK_SCN (padrao), TIME=FLASHBACK_TIME=SYSDATE, NONE=sem flashback
export EXPDP_FLASHBACK=${W_EXPDP_FLASHBACK}
# ORA- codes a ignorar na validacao do log expdp (separados por espaco, vazio=nenhum)
export EXPDP_IGNORE_ORA="${W_EXPDP_IGNORE_ORA}"
# Ferramenta de compressao dos dumps: GZIP (padrao) ou PIGZ (compressao paralela multi-thread)
export COMPRESS_TOOL=${W_COMPRESS_TOOL}
export PIGZ_THREADS=${W_PIGZ_THREADS}

ERROR_COUNT=0
export STATUS=OK
export STATUS_GERAL=OK


# ==============================================================================
# SECAO 3 - BACKUP FISICO (archives): retencao e compactacao
# ==============================================================================

export FISICO=${W_FISICO}
export RETENTION_ORI=${W_RETENTION_ORI}
export RETENTION_DEST=${W_RETENTION_DEST}
export EXTENTION=*.arc
export COMPACT_ORIGEM=${W_COMPACT_ORIGEM}


# ==============================================================================
# SECAO 4 - RMAN e CDB
# ==============================================================================

export IS_CDB=${W_IS_CDB}
export CDB_EXCLUDE_PDBS='${W_CDB_EXCLUDE}'
export RMAN=${W_RMAN}
export RETENCAO_RMAN=${_RETENCAO_RMAN}
# S: compressed backupset (recomendado - reduz 30-60% o tamanho); N: sem compressao
export RMAN_COMPRESS=${_RMAN_COMPRESS}
export DIR_RMAN=\${DIR_DMP}/rman
export RMAN_TAG_FULL=RMAN_FULL
export RMAN_TAG_ARCH=RMAN_ARCH
# S: DELETE INPUT - remove archive imediatamente apos backup (recomendado com FRA)
# N: archive fica no disco; removido apos RETENTION_DEST dias se ja backupeado
export RMAN_ARCH_DELETE_INPUT=${_RMAN_DELETE}


# ==============================================================================
# SECAO 5 - COPIA REMOTA
# ==============================================================================

export REMOTE_MODE=${W_REMOTE_MODE}
export REMOTE_STRING=${_REMOTE_STR}
export PATH_REMOTO=${_PATH_REM}
export RETENCAO_DMP_REMOTO=${_RET_REM}
# Retencao independente para backups RMAN no storage remoto
export RETENCAO_RMAN_REMOTO=${_RET_RMAN_REM}

export REMOTE_EXTRA=${W_REMOTE_EXTRA}
export REMOTE_STRING2=${_REMOTE_STR2}
export PATH_REMOTO2=${_PATH_REM2}
export RETENCAO_DMP_REMOTO2=${_RET_REM2}
export RETENCAO_RMAN_REMOTO2=${_RET_RMAN_REM2}


# ==============================================================================
# SECAO 6 - MONITORAMENTO (Zabbix)
# ==============================================================================

export TITAN=${W_TITAN}
export PATH_TITAN=${_PATH_TITAN}
export SENDER=zabbix_sender
export T_CONF=${_T_CONF}
export T_IP=${_T_IP}
export T_Host=${_T_HOST}


# ==============================================================================
# SECAO 7 - E-MAIL
# ==============================================================================

export EMAIL=${W_EMAIL}
export EMAIL_AVISO="${_EMAIL_AVISO}"
export SMTP_HOST=${_SMTP_HOST}
export SMTP_PORT=${_SMTP_PORT}
export SMTP_FROM="${_SMTP_FROM}"
export SMTP_USER="${_SMTP_USER}"
export SMTP_PASS="${_SMTP_PASS}"


# ==============================================================================
# SECAO 8 - CHECKLIST MENSAL
# ==============================================================================

export CHECKLIST=${W_CHECKLIST}
export CLIENT_NAME="${W_CLIENT_NAME}"
export EMAIL_AVISO_CHECKLIST="${W_EMAIL_CHECKLIST}"
export CHECKLIST_DISK_THRESHOLD=${W_CHECKLIST_DISK}
export CHECKLIST_TS_THRESHOLD=${W_CHECKLIST_TS}

MIGRA_EOF

OK "migra.conf gerado em ${CONF_DIR}/migra_${INSTANCE}.conf"

# Carrega o conf recem gerado
set -- "${INSTANCE}" "INSTALL"
. ${CONF_DIR}/migra_${INSTANCE}.conf

# ==============================================================================
# CONEXAO COM O BANCO
# ==============================================================================
SYS_PASSWORD=""

if [ ${MODO_ATUALIZACAO} -eq 1 ]; then
    # Atualizacao: conecta direto com o usuario da rotina (ja existe)
    _CONN_USR="${USER_EXPORT}/${USER_EXPORT_PASSWORD}@${INSTANCE}"
    INFO "Testando conexao como ${USER_EXPORT}@${INSTANCE}..."
    CONN_TEST=$(${ORACLE_HOME}/bin/sqlplus -s "${_CONN_USR}" <<EOF 2>&1
set head off pages 0 feedback off
select 'MIGRABKP_CONN_OK' from dual;
exit
EOF
)
    if echo "${CONN_TEST}" | grep -q "MIGRABKP_CONN_OK"; then
        OK "Conexao com ${INSTANCE} estabelecida (${USER_EXPORT})"
    else
        ERRO "Falha ao conectar como ${USER_EXPORT}@${INSTANCE}. Verifique TNS e credenciais."
        exit 1
    fi
else
    # Nova instalacao: pede senha do SYS
    _CONN_USR=""
    CONN_OK=0
    TENTATIVAS=0
    MAX_TENTATIVAS=3

    while [ ${CONN_OK} -eq 0 ]; do
        TENTATIVAS=$((TENTATIVAS + 1))
        echo ""
        [ ${TENTATIVAS} -gt 1 ] && echo -e "  ${YELLOW}Tentativa ${TENTATIVAS}/${MAX_TENTATIVAS}${NC}"
        echo -n "  Digite a senha do SYS do banco ${INSTANCE}: "
        read -s SYS_PASSWORD
        echo ""

        INFO "Testando conexao com o banco ${INSTANCE}..."
        CONN_TEST=$(${ORACLE_HOME}/bin/sqlplus -s "sys/${SYS_PASSWORD}@${INSTANCE} as sysdba" <<EOF 2>&1
set head off pages 0 feedback off
select 'MIGRABKP_CONN_OK' from dual;
exit
EOF
)
        if echo "${CONN_TEST}" | grep -q "MIGRABKP_CONN_OK"; then
            OK "Conexao com ${INSTANCE} estabelecida"
            CONN_OK=1
        else
            echo -e "  ${RED}[ERRO]${NC}    Senha incorreta ou falha de conexao. Tente novamente."
            if [ ${TENTATIVAS} -ge ${MAX_TENTATIVAS} ]; then
                echo -e "\n  ${RED}Numero maximo de tentativas atingido (${MAX_TENTATIVAS}).${NC}"
                echo "  Verifique a senha do SYS e o TNS para ${INSTANCE}."
                exit 1
            fi
        fi
    done
fi

# =============================================================================
# SECAO 1 - SYMLINK E PERMISSOES DOS SCRIPTS
# =============================================================================
SECAO "1/4 - Configurando /etc/migra_${INSTANCE}.conf e permissoes"

rm -f /etc/migra_${INSTANCE}.conf
ln -sf ${CONF_DIR}/migra_${INSTANCE}.conf /etc/migra_${INSTANCE}.conf
[ $? -eq 0 ] && OK "Symlink criado: /etc/migra_${INSTANCE}.conf -> ${CONF_DIR}/migra_${INSTANCE}.conf" \
             || ERRO "Falha ao criar symlink /etc/migra_${INSTANCE}.conf"

# Aviso de migracao do conf legado
if [ "${_CONF_LEGADO}" = "1" ]; then
    echo ""
    AVISO "Migracao do conf legado concluida."
    AVISO "O arquivo /etc/migra.conf NAO foi removido automaticamente."
    AVISO "Apos validar o novo formato, remova manualmente:"
    echo   "    rm -f /etc/migra.conf"
    echo ""
fi

chmod +x ${INSTALL_DIR}/*.sh
chown -R oracle:oinstall ${W_DIR_RAIZ} 2>/dev/null || chown -R oracle:dba ${W_DIR_RAIZ} 2>/dev/null
OK "Permissoes ajustadas nos scripts"

# Instala pigz se foi selecionado como ferramenta de compressao
if [ "${COMPRESS_TOOL}" = "PIGZ" ]; then
    if command -v pigz >/dev/null 2>&1; then
        OK "pigz ja instalado: $(command -v pigz)"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y pigz >/dev/null 2>&1 \
            && OK "pigz instalado via yum" \
            || ERRO "Falha ao instalar pigz via yum — instale manualmente: yum install -y pigz"
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get install -y pigz >/dev/null 2>&1 \
            && OK "pigz instalado via apt-get" \
            || ERRO "Falha ao instalar pigz — instale manualmente: apt-get install -y pigz"
    else
        AVISO "Gerenciador de pacotes nao identificado — instale pigz manualmente: yum install -y pigz"
    fi
fi

# =============================================================================
# SECAO 2 - DIRETORIOS DE BACKUP NO SO
# =============================================================================
SECAO "2/4 - Criando estrutura de diretorios"

DIRS=(
    "${DIR_TMP}"
    "${DIR_LOG}"
    "${W_DIR_RAIZ}/spool"
    "${DIR_DMP}/logico"
    "${DIR_DMP}/arch"
    "${DIR_DMP}/fisico"
    "${DIR_DMP}/rman"
    "${DIR_LOG_GERAL}"
)

for DIR in "${DIRS[@]}"; do
    if [ -d "${DIR}" ]; then
        AVISO "Ja existe: ${DIR}"
    else
        mkdir -p "${DIR}"
        [ $? -eq 0 ] && OK "Criado: ${DIR}" || ERRO "Falha ao criar: ${DIR}"
    fi
done

chown -R oracle:oinstall ${DIR_DMP} ${DIR_TMP} ${DIR_LOG} "${W_DIR_RAIZ}/spool" 2>/dev/null || \
chown -R oracle:dba      ${DIR_DMP} ${DIR_TMP} ${DIR_LOG} "${W_DIR_RAIZ}/spool" 2>/dev/null
chown -R oracle:oinstall ${DIR_LOG_GERAL} 2>/dev/null || \
chown -R oracle:dba      ${DIR_LOG_GERAL} 2>/dev/null
chmod 755 ${DIR_LOG_GERAL} "${W_DIR_RAIZ}/spool"
OK "Permissoes ajustadas nos diretorios de backup"

# Cria subdiretorios no storage remoto (logico/ e rman/)
if [ "${W_REMOTE_MODE}" = "S" ]; then
    echo ""
    INFO "Criando subdiretorios no storage remoto..."
    _REM_MOUNTED=0
    if mount | grep -q "${W_REMOTE_STRING}"; then
        _REM_MOUNTED=1
    else
        mount "${W_REMOTE_STRING}" 2>/dev/null && _REM_MOUNTED=1 || AVISO "Nao foi possivel montar ${W_REMOTE_STRING} agora. Crie os subdiretorios manualmente: ${W_REMOTE_STRING}/${W_PATH_REMOTO}/logico e ${W_REMOTE_STRING}/${W_PATH_REMOTO}/rman"
    fi
    if [ ${_REM_MOUNTED} -eq 1 ]; then
        _REM_BASE="${W_REMOTE_STRING}/${W_PATH_REMOTO}"
        mkdir -p "${_REM_BASE}/logico" "${_REM_BASE}/rman" 2>/dev/null \
            && OK "Subdiretorios criados: ${_REM_BASE}/logico e ${_REM_BASE}/rman" \
            || AVISO "Falha ao criar subdiretorios em ${_REM_BASE}"
        umount "${W_REMOTE_STRING}" 2>/dev/null
    fi
fi
if [ "${W_REMOTE_EXTRA}" = "S" ]; then
    _REM2_MOUNTED=0
    if mount | grep -q "${W_REMOTE_STRING2}"; then
        _REM2_MOUNTED=1
    else
        mount "${W_REMOTE_STRING2}" 2>/dev/null && _REM2_MOUNTED=1 || AVISO "Nao foi possivel montar ${W_REMOTE_STRING2} agora. Crie manualmente: ${W_REMOTE_STRING2}/${W_PATH_REMOTO2}/logico e .../rman"
    fi
    if [ ${_REM2_MOUNTED} -eq 1 ]; then
        _REM2_BASE="${W_REMOTE_STRING2}/${W_PATH_REMOTO2}"
        mkdir -p "${_REM2_BASE}/logico" "${_REM2_BASE}/rman" 2>/dev/null \
            && OK "Subdiretorios criados: ${_REM2_BASE}/logico e ${_REM2_BASE}/rman" \
            || AVISO "Falha ao criar subdiretorios em ${_REM2_BASE}"
        umount "${W_REMOTE_STRING2}" 2>/dev/null
    fi
fi

# =============================================================================
# SECAO 3 - CONFIGURACAO ORACLE (CDB ROOT / Non-CDB)
# =============================================================================
SECAO "3/4 - Configurando Oracle"

if [ "${IS_CDB}" = "S" ]; then
    echo ""
    echo -e "  ${BOLD}${YELLOW}Modo CDB detectado (IS_CDB=S)${NC}"
    echo -e "  ${YELLOW}Esta secao configura o CDB Root. A secao 3b cuida dos PDBs.${NC}"
    echo ""
fi

if [ ${MODO_ATUALIZACAO} -eq 0 ]; then
    CTX_CDB "Criando usuario, grants, DIRECTORY e tabelas de controle..."
    _CONN_SEC3="sys/${SYS_PASSWORD}@${INSTANCE} as sysdba"
else
    CTX_CDB "Atualizando DIRECTORY e versao (usuario ja existe)..."
    _CONN_SEC3="${USER_EXPORT}/${USER_EXPORT_PASSWORD}@${INSTANCE}"
fi

if [ ${MODO_ATUALIZACAO} -eq 0 ]; then
# --- Nova instalacao: cria usuario, grants, directory e tabelas (sysdba) ---
${ORACLE_HOME}/bin/sqlplus -s "${_CONN_SEC3}" <<EOF
set head off pages 0 feedback off serveroutput on size 1000000

DECLARE
    v_count NUMBER;
    v_ctn   VARCHAR2(20) := CASE WHEN '${IS_CDB}' = 'S' THEN ' CONTAINER=ALL' ELSE '' END;
BEGIN
    SELECT COUNT(*) INTO v_count FROM dba_users WHERE username = UPPER('${USER_EXPORT}');
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE USER ${USER_EXPORT} IDENTIFIED BY ${USER_EXPORT_PASSWORD} '||
                          'DEFAULT TABLESPACE USERS TEMPORARY TABLESPACE TEMP'||v_ctn;
        DBMS_OUTPUT.PUT_LINE('  [OK]    Usuario ${USER_EXPORT} criado');
    ELSE
        DBMS_OUTPUT.PUT_LINE('  [AVISO] Usuario ${USER_EXPORT} ja existe - mantido');
    END IF;

    EXECUTE IMMEDIATE 'GRANT CREATE SESSION       TO ${USER_EXPORT}'||v_ctn;
    EXECUTE IMMEDIATE 'GRANT CREATE TABLE         TO ${USER_EXPORT}'||v_ctn;
    EXECUTE IMMEDIATE 'GRANT UNLIMITED TABLESPACE TO ${USER_EXPORT}'||v_ctn;
    EXECUTE IMMEDIATE 'GRANT EXP_FULL_DATABASE    TO ${USER_EXPORT}'||v_ctn;
    EXECUTE IMMEDIATE 'GRANT CREATE ANY DIRECTORY TO ${USER_EXPORT}'||v_ctn;
    DBMS_OUTPUT.PUT_LINE('  [OK]    Grants de sistema concedidos'||v_ctn);

    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON v_\$database      TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON v_\$pdbs          TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON dba_datapump_jobs TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON dba_objects       TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON sys.dba_tables    TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON dba_tablespaces   TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON dba_data_files    TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'GRANT SELECT ON cdb_data_files    TO ${USER_EXPORT}'||v_ctn; EXCEPTION WHEN OTHERS THEN NULL; END;
    DBMS_OUTPUT.PUT_LINE('  [OK]    Grants em views de dicionario concedidos');

    IF '${IS_CDB}' = 'S' THEN
        BEGIN
            EXECUTE IMMEDIATE 'ALTER USER ${USER_EXPORT} SET CONTAINER_DATA=ALL CONTAINER=CURRENT';
            DBMS_OUTPUT.PUT_LINE('  [OK]    SET CONTAINER_DATA=ALL concedido (CDB)');
        EXCEPTION WHEN OTHERS THEN
            DBMS_OUTPUT.PUT_LINE('  [AVISO] SET CONTAINER_DATA falhou: '||SQLERRM);
        END;
    END IF;

    SELECT COUNT(*) INTO v_count FROM dba_directories WHERE directory_name = UPPER('${DIRECTORY_ORACLE}');
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [OK]    Directory ${DIRECTORY_ORACLE} criado -> ${DIR_DMP}/logico');
    ELSE
        EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [AVISO] Directory ${DIRECTORY_ORACLE} ja existia - atualizado');
    END IF;
    EXECUTE IMMEDIATE 'GRANT READ, WRITE ON DIRECTORY ${DIRECTORY_ORACLE} TO ${USER_EXPORT} WITH GRANT OPTION';
    BEGIN
        EXECUTE IMMEDIATE 'GRANT READ, WRITE ON DIRECTORY ${DIRECTORY_ORACLE} TO oracle';
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
    DBMS_OUTPUT.PUT_LINE('  [OK]    Grants no directory concedidos');

    SELECT COUNT(*) INTO v_count FROM dba_tables
    WHERE owner = UPPER('${USER_EXPORT}') AND table_name = 'EXCLUDE_OWNER';
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE TABLE ${USER_EXPORT}.exclude_owner (owner VARCHAR2(128) PRIMARY KEY)';
        DBMS_OUTPUT.PUT_LINE('  [OK]    Tabela exclude_owner criada');
    ELSE
        DBMS_OUTPUT.PUT_LINE('  [AVISO] Tabela exclude_owner ja existe - mantida');
    END IF;

    SELECT COUNT(*) INTO v_count FROM dba_tables
    WHERE owner = UPPER('${USER_EXPORT}') AND table_name = 'VERSION_BKP';
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE TABLE ${USER_EXPORT}.version_bkp (version VARCHAR2(10))';
        EXECUTE IMMEDIATE 'INSERT INTO ${USER_EXPORT}.version_bkp VALUES (''${VERSION}'')';
        DBMS_OUTPUT.PUT_LINE('  [OK]    Tabela version_bkp criada com versao ${VERSION}');
    ELSE
        EXECUTE IMMEDIATE 'UPDATE ${USER_EXPORT}.version_bkp SET version = ''${VERSION}''';
        DBMS_OUTPUT.PUT_LINE('  [AVISO] version_bkp atualizada para versao ${VERSION}');
    END IF;
END;
/

MERGE INTO ${USER_EXPORT}.exclude_owner t
USING (
    SELECT 'SYS' AS owner FROM dual UNION ALL SELECT 'SYSTEM' FROM dual UNION ALL
    SELECT 'PUBLIC' FROM dual UNION ALL SELECT 'OUTLN' FROM dual UNION ALL
    SELECT 'DIP' FROM dual UNION ALL SELECT 'TSMSYS' FROM dual UNION ALL
    SELECT 'SYSMAN' FROM dual UNION ALL SELECT 'ORACLE_OCM' FROM dual UNION ALL
    SELECT 'DBSNMP' FROM dual UNION ALL SELECT 'APPQOSSYS' FROM dual UNION ALL
    SELECT 'WMSYS' FROM dual UNION ALL SELECT 'EXFSYS' FROM dual UNION ALL
    SELECT 'CTXSYS' FROM dual UNION ALL SELECT 'MDSYS' FROM dual UNION ALL
    SELECT 'ORDSYS' FROM dual UNION ALL SELECT 'ORDDATA' FROM dual UNION ALL
    SELECT 'ORDPLUGINS' FROM dual UNION ALL SELECT 'SI_INFORMTN_SCHEMA' FROM dual UNION ALL
    SELECT 'XDB' FROM dual UNION ALL SELECT 'XS\$NULL' FROM dual UNION ALL
    SELECT 'FLOWS_FILES' FROM dual UNION ALL SELECT 'APEX_03020001' FROM dual UNION ALL
    SELECT 'APEX_030200' FROM dual UNION ALL SELECT 'LBACSYS' FROM dual UNION ALL
    SELECT 'OJVMSYS' FROM dual UNION ALL SELECT 'OLAPSYS' FROM dual UNION ALL
    SELECT 'SCOTT' FROM dual UNION ALL SELECT 'GSMADMIN_INTERNAL' FROM dual UNION ALL
    SELECT 'GSMCATUSER' FROM dual UNION ALL SELECT 'GSMUSER' FROM dual UNION ALL
    SELECT 'AUDSYS' FROM dual UNION ALL SELECT 'DBSFWUSER' FROM dual UNION ALL
    SELECT 'DVF' FROM dual UNION ALL SELECT 'DVSYS' FROM dual UNION ALL
    SELECT 'OWBSYS' FROM dual UNION ALL SELECT 'ANONYMOUS' FROM dual UNION ALL
    SELECT 'SAPIENSTESTE' FROM dual UNION ALL SELECT 'TITAN' FROM dual UNION ALL
    SELECT 'REMOTE_SCHEDULER_AGENT' FROM dual UNION ALL
    SELECT UPPER('${USER_EXPORT}') FROM dual
) s ON (t.owner = s.owner)
WHEN NOT MATCHED THEN INSERT (owner) VALUES (s.owner);
COMMIT;

SELECT '  [OK]    exclude_owner: '||COUNT(*)||' schemas excluidos do backup logico'
FROM ${USER_EXPORT}.exclude_owner;
SELECT '  [OK]    version_bkp: versao = '||version FROM ${USER_EXPORT}.version_bkp;

exit
EOF
else
# --- Atualizacao: usuario ja existe - atualiza apenas DIRECTORY e version_bkp ---
${ORACLE_HOME}/bin/sqlplus -s "${_CONN_SEC3}" <<EOF
set head off pages 0 feedback off serveroutput on size 1000000

DECLARE
    v_count NUMBER;
BEGIN
    -- Atualiza path do DIRECTORY (pode ter mudado na reconfiguracao)
    SELECT COUNT(*) INTO v_count FROM all_directories WHERE directory_name = UPPER('${DIRECTORY_ORACLE}');
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [OK]    Directory ${DIRECTORY_ORACLE} criado -> ${DIR_DMP}/logico');
    ELSE
        EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [AVISO] Directory ${DIRECTORY_ORACLE} atualizado -> ${DIR_DMP}/logico');
    END IF;

    -- Atualiza versao
    SELECT COUNT(*) INTO v_count FROM user_tables WHERE table_name = 'VERSION_BKP';
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE TABLE version_bkp (version VARCHAR2(10))';
        EXECUTE IMMEDIATE 'INSERT INTO version_bkp VALUES (''${VERSION}'')';
        DBMS_OUTPUT.PUT_LINE('  [OK]    Tabela version_bkp criada com versao ${VERSION}');
    ELSE
        EXECUTE IMMEDIATE 'UPDATE version_bkp SET version = ''${VERSION}''';
        DBMS_OUTPUT.PUT_LINE('  [OK]    version_bkp atualizada para versao ${VERSION}');
    END IF;
END;
/
exit
EOF
fi

SQL_STATUS=$?
if [ ${SQL_STATUS} -eq 0 ]; then
    if [ "${IS_CDB}" = "S" ]; then
        CTX_CDB "Configuracao do CDB Root concluida com sucesso"
    else
        OK "Configuracao Oracle concluida com sucesso"
        LISTAR_E_EXCLUIR_OWNERS "${INSTANCE}" \
            "${_CONN_USR}" ""
    fi
else
    ERRO "Falha na configuracao Oracle (exit code: ${SQL_STATUS})"
fi

# =============================================================================
# SECAO 3b - CONFIGURACAO POR PDB (somente IS_CDB=S)
# =============================================================================
if [ "${IS_CDB}" = "S" ]; then
    SECAO "3b/4 - Configurando PDBs individualmente (modo CDB)"
    echo ""
    echo -e "  ${BOLD}${YELLOW}Cada PDB precisa do seu proprio DIRECTORY e exclude_owner${NC}"
    echo -e "  ${YELLOW}porque o expdp conecta diretamente no PDB ao exportar.${NC}"
    echo ""

    _CONN_PDB="sys/${SYS_PASSWORD}@${INSTANCE} as sysdba"
    [ ${MODO_ATUALIZACAO} -eq 1 ] && _CONN_PDB="${USER_EXPORT}/${USER_EXPORT_PASSWORD}@${INSTANCE}"
    PDB_LIST=$(${ORACLE_HOME}/bin/sqlplus -s "${_CONN_PDB}" <<EOF 2>/dev/null | grep -v "^Warning:"
set head off pages 0 feedback off
select name from v\$pdbs where open_mode='READ WRITE' and name not in ('CDB\$ROOT','PDB\$SEED');
exit
EOF
)
    [ -z "${PDB_LIST}" ] && AVISO "Nenhum PDB aberto encontrado" \
                         || INFO "PDBs encontrados: $(echo ${PDB_LIST} | tr '\n' ' ')"

    for PDB in ${PDB_LIST}; do
        if echo "${CDB_EXCLUDE_PDBS}" | tr ' ' '\n' | grep -qFx "${PDB}"; then
            AVISO "PDB ${PDB} na lista CDB_EXCLUDE_PDBS - ignorado"
            continue
        fi

        echo ""
        _DASHES=$(printf '%*s' $((48-${#PDB})) '' | tr ' ' '-')
        echo -e "  ${BOLD}${GREEN}+-- PDB: ${PDB} ${_DASHES}+${NC}"

        if [ ${MODO_ATUALIZACAO} -eq 0 ]; then
        # --- Nova instalacao: cria DIRECTORY, tabelas, grants (sysdba) ---
        ${ORACLE_HOME}/bin/sqlplus -s "sys/${SYS_PASSWORD}@${INSTANCE} as sysdba" <<EOF
set head off pages 0 feedback off serveroutput on size 1000000
ALTER SESSION SET CONTAINER = ${PDB};
DECLARE
    v_count NUMBER;
BEGIN
    DBMS_OUTPUT.PUT_LINE('  [PDB: ${PDB}] Container: '||SYS_CONTEXT('USERENV','CON_NAME'));
    SELECT COUNT(*) INTO v_count FROM dba_directories WHERE directory_name = UPPER('${DIRECTORY_ORACLE}');
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [OK]    [PDB: ${PDB}] DIRECTORY ${DIRECTORY_ORACLE} criado');
    ELSE
        EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [AVISO] [PDB: ${PDB}] DIRECTORY ${DIRECTORY_ORACLE} atualizado');
    END IF;
    EXECUTE IMMEDIATE 'GRANT READ, WRITE ON DIRECTORY ${DIRECTORY_ORACLE} TO ${USER_EXPORT}';
    DBMS_OUTPUT.PUT_LINE('  [OK]    [PDB: ${PDB}] Grant READ/WRITE concedido');
    SELECT COUNT(*) INTO v_count FROM dba_tables
    WHERE owner = UPPER('${USER_EXPORT}') AND table_name = 'EXCLUDE_OWNER';
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE TABLE ${USER_EXPORT}.exclude_owner (owner VARCHAR2(128) PRIMARY KEY)';
        DBMS_OUTPUT.PUT_LINE('  [OK]    [PDB: ${PDB}] Tabela exclude_owner criada');
    ELSE
        DBMS_OUTPUT.PUT_LINE('  [AVISO] [PDB: ${PDB}] Tabela exclude_owner ja existe');
    END IF;
END;
/
MERGE INTO ${USER_EXPORT}.exclude_owner t
USING (
    SELECT 'SYS' AS owner FROM dual UNION ALL SELECT 'SYSTEM' FROM dual UNION ALL
    SELECT 'PUBLIC' FROM dual UNION ALL SELECT 'OUTLN' FROM dual UNION ALL
    SELECT 'DIP' FROM dual UNION ALL SELECT 'TSMSYS' FROM dual UNION ALL
    SELECT 'SYSMAN' FROM dual UNION ALL SELECT 'ORACLE_OCM' FROM dual UNION ALL
    SELECT 'DBSNMP' FROM dual UNION ALL SELECT 'APPQOSSYS' FROM dual UNION ALL
    SELECT 'WMSYS' FROM dual UNION ALL SELECT 'EXFSYS' FROM dual UNION ALL
    SELECT 'CTXSYS' FROM dual UNION ALL SELECT 'MDSYS' FROM dual UNION ALL
    SELECT 'ORDSYS' FROM dual UNION ALL SELECT 'ORDDATA' FROM dual UNION ALL
    SELECT 'ORDPLUGINS' FROM dual UNION ALL SELECT 'SI_INFORMTN_SCHEMA' FROM dual UNION ALL
    SELECT 'XDB' FROM dual UNION ALL SELECT 'XS\$NULL' FROM dual UNION ALL
    SELECT 'FLOWS_FILES' FROM dual UNION ALL SELECT 'APEX_03020001' FROM dual UNION ALL
    SELECT 'APEX_030200' FROM dual UNION ALL SELECT 'LBACSYS' FROM dual UNION ALL
    SELECT 'OJVMSYS' FROM dual UNION ALL SELECT 'OLAPSYS' FROM dual UNION ALL
    SELECT 'SCOTT' FROM dual UNION ALL SELECT 'GSMADMIN_INTERNAL' FROM dual UNION ALL
    SELECT 'GSMCATUSER' FROM dual UNION ALL SELECT 'GSMUSER' FROM dual UNION ALL
    SELECT 'AUDSYS' FROM dual UNION ALL SELECT 'DBSFWUSER' FROM dual UNION ALL
    SELECT 'DVF' FROM dual UNION ALL SELECT 'DVSYS' FROM dual UNION ALL
    SELECT 'OWBSYS' FROM dual UNION ALL SELECT 'ANONYMOUS' FROM dual UNION ALL
    SELECT 'SAPIENSTESTE' FROM dual UNION ALL SELECT 'TITAN' FROM dual UNION ALL
    SELECT 'REMOTE_SCHEDULER_AGENT' FROM dual UNION ALL
    SELECT UPPER('${USER_EXPORT}') FROM dual
) s ON (t.owner = s.owner)
WHEN NOT MATCHED THEN INSERT (owner) VALUES (s.owner);
COMMIT;
SELECT '  [OK]    [PDB: ${PDB}] exclude_owner: '||COUNT(*)||' schemas configurados'
FROM ${USER_EXPORT}.exclude_owner;
exit
EOF
else
        # --- Atualizacao: DIRECTORY via usuario da rotina (tem CREATE ANY DIRECTORY) ---
        ${ORACLE_HOME}/bin/sqlplus -s "${USER_EXPORT}/${USER_EXPORT_PASSWORD}@${INSTANCE}" <<EOF
set head off pages 0 feedback off serveroutput on size 1000000
ALTER SESSION SET CONTAINER = ${PDB};
DECLARE
    v_count NUMBER;
BEGIN
    DBMS_OUTPUT.PUT_LINE('  [PDB: ${PDB}] Container: '||SYS_CONTEXT('USERENV','CON_NAME'));
    SELECT COUNT(*) INTO v_count FROM all_directories WHERE directory_name = UPPER('${DIRECTORY_ORACLE}');
    IF v_count = 0 THEN
        EXECUTE IMMEDIATE 'CREATE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [OK]    [PDB: ${PDB}] DIRECTORY ${DIRECTORY_ORACLE} criado');
    ELSE
        EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY ${DIRECTORY_ORACLE} AS ''${DIR_DMP}/logico''';
        DBMS_OUTPUT.PUT_LINE('  [AVISO] [PDB: ${PDB}] DIRECTORY ${DIRECTORY_ORACLE} atualizado');
    END IF;
    BEGIN
        EXECUTE IMMEDIATE 'GRANT READ, WRITE ON DIRECTORY ${DIRECTORY_ORACLE} TO ${USER_EXPORT}';
        DBMS_OUTPUT.PUT_LINE('  [OK]    [PDB: ${PDB}] Grant READ/WRITE concedido');
    EXCEPTION WHEN OTHERS THEN
        DBMS_OUTPUT.PUT_LINE('  [AVISO] [PDB: ${PDB}] Grant READ/WRITE: '||SQLERRM);
    END;
END;
/
exit
EOF
fi

        PDB_STATUS=$?
        echo -e "  ${BOLD}${GREEN}+$(printf -- '-%.0s' {1..55})+${NC}"
        if [ ${PDB_STATUS} -eq 0 ]; then
            CTX_PDB "${PDB}" "Configuracao concluida com sucesso"
            LISTAR_E_EXCLUIR_OWNERS "${PDB}" \
                "${_CONN_PDB}" \
                "ALTER SESSION SET CONTAINER = ${PDB};"
        else
            ERRO "Falha ao configurar PDB ${PDB} (exit code: ${PDB_STATUS})"
        fi
    done
fi

# =============================================================================
# LIMPEZA DE ARCHIVES EXPIRADOS (migracao de rotina manual para RMAN)
# Aparece apenas em atualizacao de instalacao existente com RMAN habilitado.
# Rotinas antigas apagavam archives via find/rm sem notificar o RMAN, deixando
# registros orfaos no catalogo interno (controlfile). Sem essa limpeza, o RMAN
# pode falhar na primeira execucao ao tentar acessar archives inexistentes.
# =============================================================================
if [ ${MODO_ATUALIZACAO} -eq 1 ] && [ "${W_RMAN}" = "S" ]; then
    echo ""
    echo -e "  ${BOLD}${YELLOW}Limpeza de Archives Expirados${NC}"
    echo ""
    echo "  Se a instalacao anterior gerenciava archives manualmente (find/rm sem"
    echo "  notificar o RMAN), podem existir registros orfaos no catalogo interno."
    echo "  Rodar CROSSCHECK + DELETE EXPIRED agora evita erros na primeira execucao do RMAN."
    echo ""
    echo -n "  Executar CROSSCHECK ARCHIVELOG + DELETE EXPIRED agora? [S/n]: "
    read _CLEAN_ARCH
    echo ""

    case "${_CLEAN_ARCH}" in
        n|N|nao|NAO|Nao)
            INFO "Limpeza de archives pulada. Rode manualmente se necessario:"
            echo "    rman target / nocatalog"
            echo "    CROSSCHECK ARCHIVELOG ALL;"
            echo "    DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;"
            ;;
        *)
            INFO "Executando crosscheck de archives via RMAN..."
            export ORACLE_HOME="${W_ORACLE_HOME}"
            export ORACLE_SID="${INSTANCE}"

            _RMAN_OUT=$(su -s /bin/bash oracle -c "
                export ORACLE_HOME='${W_ORACLE_HOME}'
                export ORACLE_SID='${INSTANCE}'
                export PATH=\$PATH:\$ORACLE_HOME/bin
                \$ORACLE_HOME/bin/rman target / nocatalog 2>/dev/null <<REOF
CROSSCHECK ARCHIVELOG ALL;
DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
EXIT;
REOF
            " 2>&1)

            if echo "${_RMAN_OUT}" | grep -qi "deleted\|no expired\|specification does not match"; then
                OK "Crosscheck e limpeza de archives concluidos"
            elif echo "${_RMAN_OUT}" | grep -qi "RMAN-\|ORA-"; then
                AVISO "RMAN retornou avisos - verifique manualmente:"
                echo "${_RMAN_OUT}" | grep -i "RMAN-\|ORA-" | head -5 | sed 's/^/    /'
            else
                OK "Crosscheck concluido (nenhum archive expirado encontrado)"
            fi
            ;;
    esac
fi

# =============================================================================
# SECAO 4 - VALIDACAO FINAL
# =============================================================================
SECAO "4/4 - Validacao final"

for SCR in bkp_logico.sh bkp_arch.sh bkp_rman_full.sh bkp_rman_arch.sh bkp_fisico.sh coleta.sh checklist.sh send_mail.sh setup.sh deinstall.sh; do
    [ -x "${INSTALL_DIR}/${SCR}" ] && OK "${SCR}" || AVISO "${SCR} - nao encontrado ou sem permissao de execucao"
done

[ -L "/etc/migra_${INSTANCE}.conf" ] && OK "/etc/migra_${INSTANCE}.conf -> $(readlink /etc/migra_${INSTANCE}.conf)" \
                                      || ERRO "/etc/migra_${INSTANCE}.conf nao e um symlink"

for DIR in "${DIR_TMP}" "${DIR_LOG}" "${DIR_DMP}/logico" "${DIR_DMP}/rman" "${DIR_LOG_GERAL}"; do
    [ -d "${DIR}" ] && OK "${DIR}" || ERRO "${DIR} - ausente"
done

_CONN_VERIFY="sys/${SYS_PASSWORD}@${INSTANCE} as sysdba"
[ ${MODO_ATUALIZACAO} -eq 1 ] && _CONN_VERIFY="${USER_EXPORT}/${USER_EXPORT_PASSWORD}@${INSTANCE}"
USR_CHECK=$(${ORACLE_HOME}/bin/sqlplus -s "${_CONN_VERIFY}" <<EOF 2>/dev/null | grep -v "^Warning:"
set head off pages 0 feedback off
select 'OK' from all_users where username=UPPER('${USER_EXPORT}');
exit
EOF
)
echo "${USR_CHECK}" | grep -q "OK" \
    && OK  "Usuario ${USER_EXPORT} existe no banco" \
    || ERRO "Usuario ${USER_EXPORT} nao encontrado no banco"

DIR_CHECK=$(${ORACLE_HOME}/bin/sqlplus -s "${_CONN_VERIFY}" <<EOF 2>/dev/null | grep -v "^Warning:"
set head off pages 0 feedback off
select 'OK' from all_directories where directory_name=UPPER('${DIRECTORY_ORACLE}');
exit
EOF
)
echo "${DIR_CHECK}" | grep -q "OK" \
    && OK  "DIRECTORY ${DIRECTORY_ORACLE} existe no banco" \
    || ERRO "DIRECTORY ${DIRECTORY_ORACLE} nao encontrado no banco"

VER_CHECK=$(${ORACLE_HOME}/bin/sqlplus -s "${_CONN_VERIFY}" <<EOF 2>/dev/null | grep -v "^Warning:"
set head off pages 0 feedback off
select version from ${USER_EXPORT}.version_bkp;
exit
EOF
)
_VER=$(echo "${VER_CHECK}" | tr -d ' ')
[ -n "${_VER}" ] \
    && OK  "Versao registrada no banco: ${_VER}" \
    || ERRO "Tabela version_bkp nao encontrada para ${USER_EXPORT}"

# =============================================================================
# RESUMO DA INSTALACAO
# =============================================================================
echo ""
echo -e "${BOLD}${BLUE}"
echo "  ============================================================"
echo "   RESUMO DA INSTALACAO"
echo "  ============================================================"
echo -e "${NC}"
echo "  Instancia  : ${INSTANCE}"
echo "  Versao     : ${VERSION}"
echo "  Dir Raiz   : ${W_DIR_RAIZ}"
echo "  Scripts    : ${INSTALL_DIR}"
echo "  Config     : /etc/migra_${INSTANCE}.conf -> ${CONF_DIR}/migra_${INSTANCE}.conf"
echo "  Backups    : ${DIR_DMP}"
echo "  Logs exec  : ${DIR_LOG}"
echo "  Logs gerais: ${DIR_LOG_GERAL}"
echo ""

if [ ${ERROS} -eq 0 ]; then
    echo -e "  ${GREEN}${BOLD}Instalacao concluida com SUCESSO\!${NC}"
else
    echo -e "  ${RED}${BOLD}Instalacao concluida com ${ERROS} ERRO(s) - revisar itens acima.${NC}"
fi

# =============================================================================
# SUGESTAO DE CRON (dinamica)
# =============================================================================
echo ""
echo -e "${BOLD}${BLUE}"
echo "  ============================================================"
echo "   SUGESTAO DE CRON (crontab -e como oracle)"
echo "  ============================================================"
echo -e "${NC}"

cat <<CRON
######################################################
###                Backup MigraTI                  ###
###     Telefone para suporte (47) 3328-0996       ###
###              www.migrati.com.br                ###
######################################################
# MigraBKP ${VERSION} - Instancia: ${INSTANCE} - Instalado em: $(date '+%d/%m/%Y')
# IS_CDB: ${IS_CDB}

# Backup Logico EXPDP por schema (OWNER) - diariamente as 23h
00 23 * * * sh ${INSTALL_DIR}/bkp_logico.sh ${INSTANCE} OWNER >>/dev/null

CRON

[ "${W_EXPDP_FULL}" = "S" ] && cat <<CRON
# Backup Logico EXPDP FULL - domingos as 05h
00 05 * * 0 sh ${INSTALL_DIR}/bkp_logico.sh ${INSTANCE} FULL >>/dev/null

CRON

[ "${W_RMAN}" = "S" ] && cat <<CRON
# RMAN Full Database - diariamente a 01h
00 01 * * * sh ${INSTALL_DIR}/bkp_rman_full.sh ${INSTANCE} >>/dev/null
# RMAN Archivelog - a cada 2 horas
05 */2 * * * sh ${INSTALL_DIR}/bkp_rman_arch.sh ${INSTANCE} >>/dev/null

CRON

[ "${W_FISICO}" = "S" ] && cat <<CRON
# Backup Fisico de Archives - diariamente as 22h
00 22 * * * sh ${INSTALL_DIR}/bkp_fisico.sh ${INSTANCE} hotbkp >>/dev/null

CRON

cat <<CRON
# Coleta de Estatisticas - diariamente as 04h00
00 04 * * * sh ${INSTALL_DIR}/coleta.sh ${INSTANCE} >>/dev/null

CRON

[ "${W_CHECKLIST}" = "S" ] && cat <<CRON

# Checklist Mensal MigraTI - dia 20 de cada mes as 06h30
# ATENCAO: adicionar este entry APENAS UMA VEZ por servidor (nao duplicar para cada instancia)
30 06 20 * * sh ${INSTALL_DIR}/checklist.sh >>/dev/null
CRON

echo ""
exit ${ERROS}
