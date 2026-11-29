# Fase 0 · Imágenes y configuración

Los Dockerfiles multietapa entregan Nginx, API Node.js y worker con usuario de ejecución sin privilegios. La API obtiene los destinos SQL, MongoDB, Redis y AMQP de variables de entorno. Kubernetes enlaza ConfigMaps y Secrets; los valores reales se mantienen fuera de Git.

Para validar en desarrollo ejecuta lint y pruebas en `application/`, construye `web/` y revisa `/healthz` y `/readyz` por el Service o Ingress autorizado. Las sondas devolvieron HTTP 200 durante la validación. Se eligió GHCR con etiquetas por SHA y semver; usa el digest para identificar la imagen verificada. [Código de aplicación](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/tree/main/application) · [Web](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/tree/main/web) · [Convención de imágenes](https://github.com/Davidisai28/sistema-distribuido-kubernetes-entrega/blob/main/.github/CI.md)
