# Funciones del escenario de credenciales aislado, invocadas por data_operators_lab.
prepare_lab_sops() {
  export SOPS_AGE_KEY_FILE="$root/roles-age.key"
  age-keygen -o "$SOPS_AGE_KEY_FILE" 2>"$root/roles-age.log"
  age_recipient=$(age-keygen -y "$SOPS_AGE_KEY_FILE")
}

create_sops_data_secret() (
  local name=$1
  shift
  local arg key input="$root/$name.yaml" cipher="$root/$name.sops.yaml"
  lab create secret generic "$name" "$@" --dry-run=client -o yaml > "$input"
  sops encrypt --age "$age_recipient" --encrypted-regex '^(data|stringData)$' "$input" > "$cipher"
  for arg do
    key=${arg#--from-literal=}
    key=${key%%=*}
    grep -Fq "    $key: ENC[" "$cipher"
  done
  sops decrypt "$cipher" | lab create -f -
  sha256sum "$cipher" | sed "s|$root/||" >> "$evidence/secretos-sops.sha256"
  rm -f -- "$input" "$cipher"
)

expect_denial() {
  local pattern=$1
  shift
  local output="$root/role-denial.log"
  if "$@" >"$output" 2>&1; then
    printf '%s\n' 'La operación que debía rechazarse fue aceptada.' >&2
    return 1
  fi
  grep -Eiq "$pattern" "$output" || {
    printf '%s\n' 'La operación falló sin el código de autorización esperado.' >&2
    return 1
  }
}

verify_data_roles() {
  case "$engine" in
    galera)
      local host
      host=$(lab get pod "$leader" -o jsonpath='{.status.podIP}')
      [[ $(sql "$reader_pass" -h "$host" -u catalog_reader catalog -e "SELECT id FROM p24;") == "$marker" ]]
      expect_denial 'ERROR 1142 .*INSERT command denied' \
        sql "$reader_pass" -h "$host" -u catalog_reader catalog -e "INSERT INTO p24 VALUES ('denegado');"
      printf '%s\n' 'MariaDB: SELECT autorizado e INSERT denegado al lector.' ;;
    mongo)
      mongo catalog_reader "$reader_pass" \
        "if (!db.product_reviews.findOne({_id:'$marker'})) quit(1);"
      expect_denial 'not authorized' mongo catalog_reader "$reader_pass" \
        "db.product_reviews.insertOne({_id:'denegado'});"
      expect_denial 'not authorized' mongo catalog_review_writer "$writer_pass" \
        "db.product_reviews.deleteOne({_id:'$marker'});"
      expect_denial 'not authorized' mongo catalog_review_writer "$writer_pass" \
        "db.outside_scope.insertOne({_id:'denegado'});"
      printf '%s\n' 'MongoDB: lectura e inserción autorizadas por rol; escritura del lector, borrado y acceso fuera de colección denegados.' ;;
    redis)
      [[ $(redis_app "$redis_host" GET store:products:cheapest) == "$marker" ]]
      expect_denial 'NOPERM' redis_app "$redis_host" SET outside:scope "$marker"
      expect_denial 'NOPERM' redis_app "$redis_host" CONFIG GET dir
      printf '%s\n' 'Redis: lectura y escritura de caché autorizadas; clave ajena y configuración denegadas.' ;;
  esac | tee "$evidence/result.txt"
}
