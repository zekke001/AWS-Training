#!/usr/bin/env bash
# Ejecutar desde datos/ con: bash ../carga-opcional.sh nombre-del-bucket
set -eu
BUCKET_NAME=${1:?Indica el nombre del bucket como primer argumento}
for x in $(ls -1 *.txt); do aws s3 cp ${x} s3://${BUCKET_NAME}/$RANDOM/$RANDOM/$RANDOM/${x}; done
