# Publicación de una copia independiente

La publicación del repositorio privado `sistema-distribuido-kubernetes`
queda condicionada al permiso del profesor para redistribuir el código y el
historial, con los avisos de atribución que indique.

1. Crear una copia Git independiente en otro directorio y verificar su ruta,
   rama base y ausencia de un remoto de escritura. Incorporar los avances
   locales mediante una lista explícita de archivos revisados.
2. Sanear el historial únicamente en esa copia. Sustituir las credenciales
   VRRP históricas usando un mapa privado fuera del repositorio. Sustituir
   los valores de ejemplo sensibles, retirar `.DS_Store` y retirar o
   reemplazar las capturas que muestran rutas de usuario o datos personales.
   Conservar la autoría y los avisos originales. El saneamiento cambia los SHA.
3. Revisar el árbol y todas las referencias que se pretenda publicar. Repetir
   el escaneo de secretos y la comprobación específica de `auth_pass`.
   Verificar que el mapa privado, respaldos, kubeconfigs y estados Terraform
   estén fuera de Git. Validar la configuración de ejemplo con credenciales
   nuevas inyectadas fuera del repositorio.
4. Tras autorizar la publicación, vincular únicamente la copia al repositorio
   privado nuevo y publicar solo la rama revisada. La rotación de credenciales
   activas es una operación aparte, coordinada con el proyecto anterior.
