# ComidasPopulares.Base

## Correo de fluctuación de recetas

En el detalle de productos, el precio anterior es el coste unitario directo que
tenía el mejor proveedor de la misma lista antes del primer cambio pendiente de
verificación. El precio nuevo es el coste unitario directo del mejor proveedor
actual de esa lista. Si no había proveedor marcado, el precio anterior es cero.
El precio anterior se guarda al cambiar el proveedor marcado o su coste y se
descarta al verificar las líneas. Los cambios anteriores a la instalación de
esta funcionalidad no disponen de ese dato histórico.

El aviso agrupa los estados anterior y nuevo y resalta los cambios de proveedor
o marca en amarillo, incluso si el precio no cambia. El precio nuevo y el coste
estándar fijado comparten color según el cambio de precio: rojo si sube, verde
si baja y sin color si no cambia.

Para los destinatarios con «Incluir costes» desmarcado, los avisos de precios
solo se envían cuando cambia el proveedor o la marca y muestran únicamente
esos productos, sin importes. Tampoco reciben los correos de fluctuación de
coste estándar ni los de cambios de versión de receta. Con la opción marcada,
los envíos no cambian.

La verificación de precios sincroniza los componentes de LM, pero no recalcula
los costes de las recetas ni incluye su tabla de fluctuaciones en ese aviso.
Los avisos indican desde qué pantalla o proceso se originó el cambio; cuando
no es posible identificar la pantalla, se indica expresamente.
