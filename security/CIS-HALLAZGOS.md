# P7.4 · Hallazgos de kube-bench en K3s

La ejecución [46223339458](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46223339458)
evaluó un servidor K3s v1.29.15 en k3d con el perfil `k3s-cis-1.9`.
El [artefacto](https://github.com/Davidisai28/sistema-distribuido-kubernetes/actions/runs/46223339458/artifacts/15294438682)
contiene 42 PASS, 25 FAIL, 49 WARN y 14 INFO. Los resultados originales
se conservan. Los argumentos efectivos aportan evidencia independiente
de tres servidores del mismo laboratorio.

## 25 FAIL

| Controles | Clasificación y acción |
| --- | --- |
| 1.2.1, 1.2.6, 1.2.7, 1.2.8, 1.2.10, 1.2.14, 1.2.15, 1.2.29, 1.3.2, 1.3.3, 1.4.1, 1.4.2, 4.2.4 | Aplicables, corroborados por argumentos efectivos. El artefacto confirma autenticación anónima deshabilitada, Node/RBAC, NodeRestriction, ausencia de AlwaysAdmit en la lista de plugins habilitados explícitamente, cifrados ECDHE/AEAD, profiling deshabilitado, credenciales de ServiceAccounts para el controlador, scheduler local y puerto de lectura de kubelet en 0. El escáner no pudo observar esos argumentos desde el Job. |
| 1.2.4, 1.2.5, 1.2.22, 1.2.24, 1.2.25, 1.2.26, 1.3.4, 1.3.5 | Aplicables, pendientes de corroborar. Comprobar rutas y permisos de CA, certificados y claves en los argumentos de arranque del servidor aislado y la cadena TLS efectiva. Corregir parámetros únicamente si la comprobación revela una ruta ausente o credenciales inapropiadas. |
| 5.1.1, 5.1.3, 5.1.5, 5.1.6 | Aplicables. El Job sin token no podía consultar el API. Los inventarios externos cubren bindings de cluster-admin, ServiceAccounts y su uso por Pod. Falta correlacionar roles con bindings, revisar comodines y justificar tokens de componentes de sistema y operadores. Retirar permisos o tokens que sobren. |

## 49 WARN

| Controles | Clasificación y acción |
| --- | --- |
| 1.2.3, 1.2.9, 1.2.11 | Revisar políticas de admisión para ExternalIPs, limitación de eventos y descarga de imágenes. El pull de imágenes debe evaluarse junto a la política de imágenes firmadas y el acceso privado. Validar cada comportamiento sobre un clúster aislado antes de adoptar políticas globales. |
| 1.2.16, 1.2.17, 1.2.18, 1.2.19 | Auditoría habilitada en los tres servidores según el artefacto. El ensayo configura 7 días, 3 rotaciones y 20 MiB. La verificación del tamaño y retención efectiva queda pendiente para el destino y su política de conservación. |
| 1.2.20, 1.3.1, 4.2.12, 4.2.13 | Aplicables. Revisar timeout del API, umbral de recolección de Pods, cifrados del kubelet y límite de PIDs según la versión y capacidad del destino. |
| 1.2.27, 1.2.28 | El artefacto confirma cifrado de Secrets y coincidencia de hashes de configuración en tres nodos. Queda revisar el proveedor efectivo y la rotación prevista. |
| 3.1.1, 3.1.2, 3.1.3 | Aplicables. Revisar acceso humano, cuentas y credenciales de incorporación. El kubeconfig administrador de laboratorio queda acotado al runner desechable. |
| 3.2.1, 3.2.2 | La política versionada registra metadatos de Secrets, ServiceAccounts, exec, port-forward y RBAC. Falta comprobar eventos representativos y la retención en el destino. |
| 5.1.2, 5.1.4, 5.1.7, 5.1.8, 5.1.9, 5.1.10, 5.1.11, 5.1.12, 5.1.13 | Aplicables. Revisar sujetos con acceso a Secrets, creación de Pods/PV/tokens, system:masters, bind/escalate/impersonate, proxy de nodos, aprobación de CSR y administración de webhooks. Limitar grants innecesarios y documentar las cuentas operativas. |
| 5.2.1, 5.2.2, 5.2.3, 5.2.4, 5.2.5, 5.2.6, 5.2.7, 5.2.8, 5.2.9, 5.2.10, 5.2.12, 5.2.13 | Aplicables. PSA restricted cubre los namespaces del catálogo. Revisar por separado los namespaces de sistema y las excepciones del agente Collector, Wazuh y kube-bench. Conservar solo los accesos al host necesarios y justificar UID, capacidades y montaje por carga. |
| 5.2.11 | No aplicable al laboratorio Linux. Si se incorporan nodos Windows, verificar la política de HostProcess. |
| 5.3.1, 5.3.2 | Aplicables. Hay políticas del catálogo versionadas. Comprobar enforcement del CNI con tráfico permitido y denegado en los namespaces del destino. |
| 5.4.1, 5.4.2 | Aplicables. Revisar migración de credenciales de variables a archivos cuando las imágenes lo permitan y decidir si el entorno requiere almacenamiento externo. SOPS cubre el transporte cifrado. |
| 5.5.1 | Aplicable. La verificación de procedencia usa Kyverno y firmas Cosign. Comprobar que la admisión funciona en el destino con los paquetes accesibles. |
| 5.7.1, 5.7.2, 5.7.3, 5.7.4 | Aplicables. Los manifiestos separan namespaces y usan contextos de seguridad. Comprobar inventario desplegado, `RuntimeDefault`, uso del namespace default y excepciones de raíz escribible. |

La prioridad de corrección es comprobar TLS y RBAC en una fuente que el
escáner pueda consultar, eliminar permisos o tokens que excedan el uso
documentado y validar las excepciones de raíz escribible con las imágenes
de datos. P7.4 sigue parcial mientras falte esa evidencia.
