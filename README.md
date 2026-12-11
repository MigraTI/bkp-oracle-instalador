# Instalador — MigraBKP, rotina de backup Oracle MigraTI

Este repositório só distribui o `setup.sh` e o pacote **cifrado** da rotina.
O pacote muda todo dia às 00:00 UTC (21:00 em Brasília) e só abre com a chave do dia,
que a equipe MigraTI consulta no repositório privado da rotina.

```bash
curl -fsSLO https://raw.githubusercontent.com/MigraTI/bkp-oracle-instalador/main/setup.sh
bash setup.sh <ORACLE_SID>
```

O `setup.sh` pede a chave do dia antes de qualquer outra coisa. Sem ela, encerra sem
alterar nada no servidor.

## Origem

| | |
|---|---|
| Código-fonte (privado) | [MigraTI/BackupOracle](https://github.com/MigraTI/BackupOracle) |
| Publicado por | workflow `rotate-dist-key.yml` do repositório privado |
| Chave do dia | Variable `DIST_KEY_TODAY` do repositório privado |

Arquivos atualizados automaticamente pelo GitHub Actions. Não edite aqui: alterações vão no
repositório privado e são publicadas no próximo ciclo.

Última publicação: 11/12/2026, a partir de `MigraTI/BackupOracle@301d72a`.
