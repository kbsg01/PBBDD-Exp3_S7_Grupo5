/* ============================================================
  EXP3 - S7 - Programación de Bases de Datos
    Grupo 5:
    - Karla Santibáñez Gutiérrez
  -- Prerrequisitos:
    -- 1. Crear usuario PRY2206_P7 y conexión a BD PRACT7_PRY2206
    -- 2. Con usuario PRY2206_P7, crear y poblar tablas del anexo (crea_pobla_tablas_bd_CLINICA_MXSALUD.sql)
============================================================ */

-- Esta linea ejecuta el script de creación y población de tablas, con el modelo relacional del caso. 
--@crea_pobla_tablas_bd_CLINICA_MXSALUD.sql

/* ============================================================
  Caso Clícina MAXSALUD
============================================================ */

-- DROPs previos (si existen)
DROP PROCEDURE sp_generar_pago_moroso;
/
DROP TRIGGER trg_pago_atencion_valida_fechas;
/
DROP TRIGGER trg_err_proceso_bi;
/
DROP SEQUENCE seq_error_proceso;
/
DROP FUNCTION fn_nombre_especialidad;
/
DROP PACKAGE BODY pkg_maxsalud_morosidad;
/
DROP PACKAGE pkg_maxsalud_morosidad;
/

SET SERVEROUTPUT ON;
ALTER SESSION SET NLS_DATE_FORMAT = 'DD/MM/YYYY';

CREATE OR REPLACE PACKAGE pkg_maxsalud_morosidad AS
/* ============================================================
  Package: pkg_maxsalud_morosidad
  Objetivo:
    - Centralizar reglas y valores reutilizables del caso.
    - Exponer SOLO lo requerido constructores públicos:
        1) Función: porcentaje descuento 3ra edad (>70)
        2) Variable pública: valor multa por día (multa/día)
        3) Variable pública: porcentaje de descuento aplicado
============================================================ */

  /* Variable pública: se usa para “almacenar el valor de la multa” (multa/día). */
  g_multa_dia NUMBER;

  /* Variable pública: porcentaje de descuento aplicado por 3ra edad. */
  g_porcentaje_descto NUMBER;

/* ------------------------------------------------------------
  Función pública:
    Obtiene el porcentaje de descuento para pacientes >70 años,
    en base a PORC_DESCTO_3RA_EDAD.
  Parámetros:
    - p_fecha_nacimiento: fecha nac. del paciente
    - p_fecha_atencion: fecha de la atención (edad a esa fecha)
  Retorna:
    - porcentaje (NUMBER). Si no aplica, retorna 0.
------------------------------------------------------------ */
  FUNCTION fn_porcentaje_descto_3ra_edad(
    p_fecha_nacimiento IN DATE,
    p_fecha_atencion   IN DATE
  ) RETURN NUMBER;

END pkg_maxsalud_morosidad;
/

CREATE OR REPLACE PACKAGE BODY pkg_maxsalud_morosidad AS

  FUNCTION fn_porcentaje_descto_3ra_edad(
    p_fecha_nacimiento IN DATE,
    p_fecha_atencion   IN DATE
  ) RETURN NUMBER
  IS
    v_edad NUMBER;
    v_porcentaje NUMBER := 0;
  BEGIN
    /* ------------------------------------------------------------
      Cálculo de edad (sin fechas fijas):
      - MONTHS_BETWEEN entrega meses (puede ser decimal).
      - TRUNC(.../12) => edad en años cumplidos.
    --------------------------------------------------------------- */
    v_edad := TRUNC(MONTHS_BETWEEN(p_fecha_atencion, p_fecha_nacimiento) / 12);

    /* Regla estricta del enunciado: beneficio solo si edad > 70 */
    IF v_edad > 70 THEN
      BEGIN
        /* Buscar el porcentaje según rango (anno_ini..anno_ter). */
        SELECT p.porcentaje_descto
          INTO v_porcentaje
          FROM porc_descto_3ra_edad p
        WHERE v_edad BETWEEN p.anno_ini AND p.anno_ter;

      EXCEPTION
        WHEN NO_DATA_FOUND THEN
          /* Si no hay tramo definido para esa edad, no se descuenta. */
          v_porcentaje := 0;
      END;
    END IF;

    RETURN v_porcentaje;
  END fn_porcentaje_descto_3ra_edad;

END pkg_maxsalud_morosidad;
/

CREATE OR REPLACE FUNCTION fn_nombre_especialidad(
  p_esp_id IN especialidad.esp_id%TYPE
) RETURN VARCHAR2
IS
  v_nombre especialidad.nombre%TYPE;
BEGIN
/* ------------------------------------------------------------
  Obtiene el nombre de la especialidad asociada al ID (esp_id).
  (Mejor diseño: se obtiene por la PK/ID de la especialidad)
--------------------------------------------------------------- */
  SELECT e.nombre
    INTO v_nombre
    FROM especialidad e
  WHERE e.esp_id = p_esp_id;

  RETURN v_nombre;

EXCEPTION
  WHEN NO_DATA_FOUND THEN
    /* Si no existe el ID, retorna texto controlado. */
    RETURN 'SIN_ESPECIALIDAD';
END;
/

CREATE SEQUENCE seq_error_proceso
  START WITH 1
  INCREMENT BY 1
  NOCACHE;
/

CREATE OR REPLACE TRIGGER trg_err_proceso_bi
BEFORE INSERT ON errores_proceso
FOR EACH ROW
BEGIN
/* ------------------------------------------------------------
  Automatiza el correlativo para evitar intervención manual.
------------------------------------------------------------ */
  IF :NEW.nro_correlativo IS NULL THEN
    :NEW.nro_correlativo := seq_error_proceso.NEXTVAL;
  END IF;
END;
/

CREATE OR REPLACE TRIGGER trg_pago_atencion_valida_fechas
BEFORE INSERT OR UPDATE ON pago_atencion
FOR EACH ROW
DECLARE
  v_fecha_atencion atencion.fecha_atencion%TYPE;
BEGIN
  /* Obtener fecha_atencion real desde la atención asociada */
  SELECT a.fecha_atencion
    INTO v_fecha_atencion
    FROM atencion a
  WHERE a.ate_id = :NEW.ate_id;

  /* Validación 1: vencimiento debe ser >= fecha atención */
  IF :NEW.fecha_venc_pago < v_fecha_atencion THEN
    RAISE_APPLICATION_ERROR(-20001,
      'Fecha vencimiento no puede ser anterior a la fecha de atencion.');
  END IF;

  /* Validación 2: fecha_pago debe ser >= fecha atención */
  IF :NEW.fecha_pago < v_fecha_atencion THEN
    RAISE_APPLICATION_ERROR(-20002,
      'Fecha de pago no puede ser anterior a la fecha de atencion.');
  END IF;

EXCEPTION
  WHEN NO_DATA_FOUND THEN
    /* Si no existe la atención, se protege integridad del modelo */
    RAISE_APPLICATION_ERROR(-20003, 'No existe ATENCION asociada al ate_id.');
END;
/

CREATE OR REPLACE PROCEDURE sp_generar_pago_moroso (
  p_fecha_proceso IN DATE DEFAULT SYSDATE
)
IS
/* ============================================================
  Procedimiento: sp_generar_pago_moroso
  Objetivo:
    - Generar PAGO_MOROSO con atenciones pagadas fuera de plazo
      durante el AÑO ANTERIOR a la fecha de ejecución.
  Consideraciones:
    - Re-ejecución segura: TRUNCATE de tablas de salida en ejecución.
    - Multas por día se cargan en un VARRAY.
    - Uso de package para variables públicas y descuento 3ra edad.
============================================================ */

  /* ---------------------------------
    Fechas paramétricas (sin fijos)
  ------------------------------------ */
  v_anio_objetivo NUMBER(4);
  v_ini_anio DATE;
  v_fin_anio DATE;

  /* -----------------------------------------------------
    VARRAY: multas por día
    Regla negocio: varía por especialidad
  -------------------------------------------------------- */
  TYPE t_multas_dia IS VARRAY(7) OF NUMBER;

  v_multas t_multas_dia := t_multas_dia(
    1200, -- 1) Medicina General
    1300, -- 2) Traumatologia
    1700, -- 3) Neurologia y Pediatria
    1900, -- 4) Oftalmologia
    1100, -- 5) Geriatria
    2000, -- 6) Ginecologia y Gastroenterologia
    2300  -- 7) Dermatologia
  );

  /* Variables de cálculo */
  v_dias_morosidad     NUMBER;
  v_especialidad       VARCHAR2(30);
  v_multa_dia          NUMBER;
  v_porcentaje_descto  NUMBER;
  v_monto_multa        NUMBER;
  v_obs                VARCHAR2(200);
  v_edad               NUMBER;

  /* Cursor del universo a procesar, con orden solicitado */
  CURSOR c_morosidad IS
    SELECT
      p.pac_run,
      p.dv_run,
      p.pnombre, p.snombre, p.apaterno, p.amaterno,
      p.fecha_nacimiento,
      a.ate_id,
      a.fecha_atencion,
      a.costo AS costo_atencion,
      pa.fecha_venc_pago,
      pa.fecha_pago,
      m.esp_id
    FROM atencion a
    JOIN paciente p       ON p.pac_run = a.pac_run
    JOIN pago_atencion pa ON pa.ate_id = a.ate_id
    JOIN medico m         ON m.med_run = a.med_run
  WHERE pa.fecha_pago > pa.fecha_venc_pago
     /* Año anterior por fecha de pago (paramétrico) */
    AND pa.fecha_pago >= v_ini_anio
    AND pa.fecha_pago <  v_fin_anio
  ORDER BY pa.fecha_venc_pago ASC, p.apaterno ASC;

BEGIN
  /* ------------------------------
    Determinar año anterior
  ------------------------------ */
  v_anio_objetivo := EXTRACT(YEAR FROM p_fecha_proceso) - 1;

  /* Inicio año anterior: 01/01/(año anterior) */
  v_ini_anio := TRUNC(ADD_MONTHS(TRUNC(p_fecha_proceso, 'YYYY'), -12), 'YYYY');

  /* Fin exclusivo: 01/01/(año actual) */
  v_fin_anio := TRUNC(TRUNC(p_fecha_proceso, 'YYYY'), 'YYYY');

  DBMS_OUTPUT.PUT_LINE('Proceso PAGO_MOROSO - Año objetivo: ' || v_anio_objetivo);
  DBMS_OUTPUT.PUT_LINE('Rango fechas pago: ' || TO_CHAR(v_ini_anio,'DD/MM/YYYY')
                      || ' a ' || TO_CHAR(v_fin_anio,'DD/MM/YYYY') || ' (fin exclusivo)');

  /* ------------------------------
    Re-ejecución segura:
    truncar tablas en ejecución
  ------------------------------ */
  EXECUTE IMMEDIATE 'TRUNCATE TABLE pago_moroso';
  EXECUTE IMMEDIATE 'TRUNCATE TABLE errores_proceso';

  DBMS_OUTPUT.PUT_LINE('Tablas PAGO_MOROSO y ERRORES_PROCESO truncadas OK.');

  /* ------------------------------
    Procesamiento
  ------------------------------ */
  FOR r IN c_morosidad LOOP
    BEGIN
      /* Días morosidad = fecha_pago - fecha_venc_pago (en días) */
      v_dias_morosidad := TRUNC(r.fecha_pago) - TRUNC(r.fecha_venc_pago);

      /* Nombre especialidad (función almacenada requerida, por esp_id) */
      v_especialidad := fn_nombre_especialidad(r.esp_id);

      /* ------------------------------------------------------------
        Determinar multa/día según especialidad (VARRAY + CASE)
        Reglas tabla 1:
          - Medicina General => 1200
          - Traumatologia => 1300
          - Neurologia o Pediatria => 1700
          - Oftalmologia => 1900
          - Geriatria => 1100
          - Ginecologia o Gastroenterologia => 2000
          - Dermatologia => 2300
      --------------------------------------------------------------- */
      CASE v_especialidad
        WHEN 'Medicina General' THEN v_multa_dia := v_multas(1);
        WHEN 'Traumatologia'    THEN v_multa_dia := v_multas(2);
        WHEN 'Neurologia'       THEN v_multa_dia := v_multas(3);
        WHEN 'Pediatria'        THEN v_multa_dia := v_multas(3);
        WHEN 'Oftalmologia'     THEN v_multa_dia := v_multas(4);
        WHEN 'Geriatria'        THEN v_multa_dia := v_multas(5);
        WHEN 'Ginecologia'      THEN v_multa_dia := v_multas(6);
        WHEN 'Gastroenterologia' THEN v_multa_dia := v_multas(6);
        WHEN 'Dermatologia'     THEN v_multa_dia := v_multas(7);
        ELSE
          /* Si aparece una especialidad fuera del set definido */
          v_multa_dia := 0;
      END CASE;

      /* Guardar en variable pública del package */
      pkg_maxsalud_morosidad.g_multa_dia := v_multa_dia;

      /* Descuento 3ra edad (>70) (función de package requerida) */
      v_porcentaje_descto := pkg_maxsalud_morosidad.fn_porcentaje_descto_3ra_edad(
                              p_fecha_nacimiento => r.fecha_nacimiento,
                              p_fecha_atencion   => r.fecha_atencion
                            );

      /* Guardar en variable pública del package */
      pkg_maxsalud_morosidad.g_porcentaje_descto := v_porcentaje_descto;

      /* ------------------------------------------------------------
        Cálculo multa:
          base = dias_morosidad * multa_dia
          con descuento = base * (1 - porcentaje/100)
      ------------------------------------------------------------ */
      v_monto_multa := ROUND(v_dias_morosidad * v_multa_dia
                             * (1 - (v_porcentaje_descto / 100)));

      /* ------------------------------------------------------------
        OBSERVACION:
          - Si NO hay descuento -> NULL
          - Si hay descuento -> texto exacto con edad
      ------------------------------------------------------------ */
      v_edad := TRUNC(MONTHS_BETWEEN(r.fecha_atencion, r.fecha_nacimiento) / 12);

      IF v_porcentaje_descto > 0 THEN
        v_obs := 'Paciente tenía ' || v_edad ||
                ' a la fecha de atención. Se aplicó descuento paciente mayor de 70 años';
      ELSE
        v_obs := NULL;
      END IF;

      /* Insert final: formato tabla PAGO_MOROSO real */
      INSERT INTO pago_moroso (
        pac_run,
        pac_dv_run,
        pac_nombre,
        ate_id,
        fecha_venc_pago,
        fecha_pago,
        dias_morosidad,
        especialidad_atencion,
        costo_atencion,
        monto_multa,
        observacion
      ) VALUES (
        r.pac_run,
        r.dv_run,
        /* Nombre completo */
        r.pnombre || ' ' || r.snombre || ' ' || r.apaterno || ' ' || r.amaterno,
        r.ate_id,
        r.fecha_venc_pago,
        r.fecha_pago,
        v_dias_morosidad,
        v_especialidad,
        r.costo_atencion,
        v_monto_multa,
        v_obs
      );
      DBMS_OUTPUT.PUT_LINE('OK ate_id=' || r.ate_id ||
                          ' dias=' || v_dias_morosidad ||
                          ' esp=' || v_especialidad ||
                          ' multa_dia=' || v_multa_dia ||
                          ' descto=' || v_porcentaje_descto || '%' ||
                          ' monto_multa=' || v_monto_multa);
    EXCEPTION
      WHEN OTHERS THEN
        /* ============================================================
          FIX ORA-00984:
          SQLERRM no se puede usar directo en un INSERT (motor SQL).
          Se guarda primero en una variable PL/SQL y luego se inserta.
        ============================================================ */
        DECLARE
          v_err VARCHAR2(200);
        BEGIN
          /* DESCRIPCION_ERROR es VARCHAR2(200), truncar por seguridad */
          v_err := SUBSTR(SQLERRM, 1, 200);

          INSERT INTO errores_proceso (nro_correlativo, subprograma_error, descripcion_error)
          VALUES (NULL,
                  'sp_generar_pago_moroso (ate_id=' || r.ate_id || ')',
                  v_err);

          DBMS_OUTPUT.PUT_LINE('ERROR ate_id=' || r.ate_id || ' -> ' || v_err);
        END;
    END;
  END LOOP;

  COMMIT;
  DBMS_OUTPUT.PUT_LINE('Proceso finalizado y COMMIT realizado.');

END sp_generar_pago_moroso;
/


-- Validación
BEGIN
  sp_generar_pago_moroso;
END;
/

SELECT * FROM pago_moroso
ORDER BY fecha_venc_pago ASC, pac_nombre ASC;

-- Validación tabla de errores (si hubiera)
SELECT * FROM errores_proceso
ORDER BY nro_correlativo;