#!/usr/bin/env python

############################ LICENSE #################################################
## Config Backup for F5 program to manage daily backups of F5 BigIP devices
## Copyright (C) 2014 Eric Flores
##
## This program is free software; you can redistribute it and/or
## modify it under the terms of the GNU General Public License
## as published by the Free Software Foundation; either version 2
## of the License, or any later version.
##
## This program is distributed in the hope that it will be useful,
## but WITHOUT ANY WARRANTY; without even the implied warranty of
## MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
## GNU General Public License for more details.
##
## You should have received a copy of the GNU General Public License
## along with this program; if not, write to the Free Software
## Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
#####################################################################################

import os
import sys 
import time
from lib.logsimple import LogSimple
import sqlite3 as sq
from lib.EncryptionManager import EncryptionManager
from lib.icontrol_rest import iControlREST
from cryptography import x509
from cryptography.x509.oid import NameOID

# Add f5backup lib folder to sys.path
BASE_DIR=sys.path[0] 
# BigSuds timeout setting
F5Timeout=600

class BackupError(Exception):
   '''Base class for fatal errors in backup program'''
   pass

class _JobFunctions(object):
   '''
   This class contains all of the functions for the backup program 
   that need access to the shared objects.
   '''
   def __init__(self,v_log,v_db,v_dbc,v_date):
      self.error = 0
      self.dev_errors = []
      self.log = v_log
      self.db = v_db
      self.dbc = v_dbc
      self.date = v_date

   def jobid(self):
      '''
      jobid() - Create or clear job ID in DB
      and sets attr self.jobid
      Returns - int of job ID
      '''
      # Check for job on same date
      self.dbc.execute("SELECT ID FROM JOBS WHERE DATE = ?", (self.date,))
      row = self.dbc.fetchone()
      
      try:
         if row:
            # Overwrite job info if same date
            self.dbc.execute('''UPDATE JOBS SET TIME = ?, COMPLETE = 0, 
               ERRORS = 0, DEVICE_TOTAL = 0,   DEVICE_COMPLETE = 0, 
               DEVICE_W_ERRORS = '0' WHERE ID = ?''',(int(time.time()),row[0]) )
            self.db.commit()
            jobid = row[0]
         else:
            # Create new job info
            self.dbc.execute('''INSERT INTO JOBS ('DATE','TIME','ERRORS','COMPLETE',
                           'DEVICE_TOTAL','DEVICE_COMPLETE','DEVICE_W_ERRORS') 
                           VALUES (?,?,0,0,0,0,0)''', (self.date,int(time.time())) )
            self.db.commit()
            # Get new job ID
            jobid = self.dbc.lastrowid
         self.job_id = jobid
      except:
         e = sys.exc_info()[1]
         self.log.error('Can\'t update DB: job id - %s' % e )
      return jobid
   
   def add_error(self,device = ''):
      '''
      This function increments the error counter for the job,
      appends the device IDs to a list if one device has an issue
      and inserts into DB.
      '''
      self.error += 1
      #If device error add to list
      if len(device):
         self.dev_errors.append(device)
      
      # Insert error status into DB
      try:
         self.dbc.execute('''UPDATE JOBS SET ERRORS = ?, DEVICE_W_ERRORS = ? 
                        WHERE ID = ?''', (self.error,' '.join(self.dev_errors),self.job_id) )
         self.db.commit()
      except:
         e = sys.exc_info()[1]
         self.log.error('Can\'t update DB: add_error - %s' % e)
   
   def getcreds(self, deviceName,master_key_path = sys.path[0] + '/.keystore/backup.key'):
      '''
      getcreds(master_key_path) - Gets user credentials from DB 
      args - master_key_path: path to the encryption key used by EncryptionManager 
      Return - dict of creds
      '''
      # Get user and encypted pass from DB, convert to dict of str types
      encryption = EncryptionManager(master_key_path)
      self.dbc.execute("SELECT USERNAME,PASSWD FROM DEVICES WHERE NAME = ?", (deviceName,))
      username, raw_passwd = self.dbc.fetchone()
      #raw_creds = dict(list(zip( ['name','passwd'], [str(username), str(raw_passwd)] )))
      
      # Decrypt pass and return dict of creds
      return { 'name' : username, 'passwd' : encryption.decrypt(raw_passwd) }
   
   def dev_info(self,F5_obj,dev_id):
      '''
      F5_obj.get_system_info() - gets bigip info 
      from device and inserts into DB
      '''
      dinfo = F5_obj.get_system_info()
      self.dbc.execute('''UPDATE DEVICES SET VERSION = ?,
               BUILD = ?,
               MODEL = ?,
               HOSTNAME = ?,
               DEV_TYPE = ?,
               SERIAL = ?,
               ACT_PARTITION = ? 
               WHERE ID = ?''', 
               (dinfo['version'],
               dinfo['build'],
               dinfo['model'],
               dinfo['hostname'],
               dinfo['type'],
               dinfo['serial'],
               dinfo['partition'],
               dev_id)
            )
      self.db.commit() 
   
   def reconcile_certs(self,F5_obj,dev_id):
      '''
      reconcile_certs(F5_obj,dev_id) - reconcile the certs
      between the device  and certs table in the DB. The certs table is the 
      permanent table for cert reporting. 
      '''
      # Get Certs from Database
      self.log.debug('Getting list of certs from certs table.')
      self.dbc.execute('''SELECT EXPIRE,SN,SUB_CN,NAME,ID 
                              FROM CERTS WHERE DEVICE = ?''', (dev_id,))
      db_certs = {
         (expire, sn, sub_cn, name): idn
         for expire, sn, sub_cn, name, idn in self.dbc.fetchall()
      }
      # Get certs from device
      self.log.debug('Getting list of certs from device.')
      f5_certs = F5_obj.get_certificates()
      add_certs = []
      for cert in f5_certs:
         key = (cert['expirationDate'], cert['serialNumber'], cert['commonName'], cert['fullPath'])
         if db_certs.pop(key, None) is None:
            add_certs.append(
               (dev_id,
               cert['fullPath'], 
               cert['issuer'],
               cert['expirationDate'],
               cert['serialNumber'],
               cert['certificateKeySize'],
               cert['country'],
               cert['state'],
               cert['city'],
               cert['organization'],
               cert['ou'],
               cert['commonName']
            ))

      try:
         # Remove certs from DB that are no longer on the device
         self.log.debug('Removing %s certs from DB that are no longer on the device.' % len(db_certs))
         self.dbc.executemany('DELETE FROM CERTS WHERE ID = ?',
            [(idn,) for idn in db_certs.values()]
         )

         # Add new certs from device into DB
         self.log.debug('Adding %s new certs from device into DB.' % len(add_certs))
         self.dbc.executemany('''INSERT INTO CERTS ('DEVICE',
         'NAME','ISSUER','EXPIRE','SN','KEY','SUB_C',
         'SUB_S','SUB_L','SUB_O','SUB_OU','SUB_CN',ACK) 
         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,0)''', add_certs)
         self.db.commit()
      except sq.Error:
         self.log.error("Error updating certs in the database.")
         self.db.rollback()
         raise
   
   def ucs_db(self,device_dict):
      '''
      ucs_db(device_dict) - Put ucs file names into DB
      '''
      # Clear DB entries
      self.dbc.execute("DELETE FROM ARCHIVE")
      self.db.commit()
      
      file_list = []
      for dev in device_dict:
         # Get list of file from dir, match only ucs files, sort
         ucslist = os.listdir('%s/devices/%s' % (sys.path[0],dev['name']))
         ucslist = [i  for i in ucslist if '-backup.ucs' in i]
         ucslist.sort()
         
         # add files to list
         file_list += ([ (dev['id'],'%s/devices/%s/' % (sys.path[0],
                        dev['name']),ucs) for ucs in ucslist])
      
      # insert file info into DB
      self.dbc.executemany('''INSERT INTO ARCHIVE ('DEVICE','DIR','FILE') VALUES (?,?,?);''', file_list)
      self.db.commit()
   
   
   def clean_jobdb(self,num):
      '''
      clean_logdb() - Deletes old job info from
      BD as set by LOG_ARCHIVE_SIZE setting 
      '''
      self.dbc.execute('SELECT ID FROM JOBS')
      jobs = [ idn[0] for idn in self.dbc.fetchall() ]
      jobs.sort(reverse=True)
      deljobs = jobs[ num: ]
      self.dbc.executemany('DELETE FROM JOBS WHERE ID = ?', str(deljobs) )
      self.db.commit()
   
   def clean_archive(self,num):
      '''
      clean_archive() - Deletes old UCS files as
      set by UCS_ARCHIVE_SIZE setting   
      '''
      dev_folders = os.listdir(sys.path[0] + '/devices')
      for folder in dev_folders:
         # Get list of file from dir, match only ucs files, reverse sort
         ucslist = os.listdir('%s/devices/%s' % (sys.path[0], folder))
         ucslist = [i  for i in ucslist if '-backup.ucs' in i]
         ucslist.sort(reverse=True)
         # loop thought list from index of archive size onward
            # Delete files
         for ucs in ucslist[ num: ]:
            ucsfile = '%s/%s' % (folder,ucs)
            self.log.info('Deleting file: %s' % ucsfile)
            os.remove('%s/devices/%s' % (sys.path[0], ucsfile))
   
   def clean_logs(self,num):
      '''
      clean_logs() - Deletes old log files as
      set by LOG_ARCHIVE_SIZE setting
      '''
      # Get list of files, match only log files, reverse sort
      logs = os.listdir('%s/log/' % sys.path[0])
      logs = [i  for i in logs if '-backup.log' in i]
      logs.sort(reverse=True)
      for lfile in logs[ num: ]:
         self.log.info('Deleting log file: %s' % lfile)
         os.remove('%s/log/%s' % (sys.path[0],lfile))

#*************************************************************************
# MAIN 
#*************************************************************************
def main(args={}, log: LogSimple | None = None):
   date = time.strftime('%Y-%m-%d',time.localtime()) 
   inlog = True if log is not None else False
   # Open new log file. Quit if permission denied.
   if log is None:
      try:
         logfile = '%s/log/%s-backup.log' % (sys.path[0],date)
         print("sys path3: ",sys.path[0])
         print("logfile: ",logfile)
         log = LogSimple(logfile,max_files=5)
         log.setlevel('INFO')
         log.info('---------- Starting backup job. ----------')
      except:
         e = sys.exc_info()[1]
         raise BackupError('Unable to open logfile %s' % e)
   
   # Connect to DB
   try:
      db = sq.connect(sys.path[0] + '/db/main.db')
      log.info('Connected to database.')
   except:
      e = sys.exc_info()[1]
      log.critical('Can\'t open database - %s' % e)
      log.critical('Terminating backup job.')
      log.close()
      raise BackupError('Can\'t connect to DB - %s' % e)

   
   dbc = db.cursor()

   if not inlog:
      # Get log level from DB and reset in logging object
      log.info('Set log level from DB')
      dbc.execute("SELECT LEVEL FROM LOGGING WHERE NAME = 'BACKUPJOB'")
      loglevel = str(dbc.fetchone()[0])
      log.setlevel( loglevel )
      log.info('Log Level set to %s.' % loglevel )

   # Create job object
   job = _JobFunctions(log,db,dbc,date)
   
   # Local vars
   dev_complete = 0
   job_id = job.jobid()
   log.debug('Getting job ID: %s' % job_id)

   # Get credentials from DB
#   log.debug('Retrieving credentials from DB.')
#   try:
#      creds = job.getcreds()
#   except:
#      e = sys.exc_info()[1]
#      log.critical('f5backup_lib.py: Can\'t get credentials from DB - %s' % e)
#      log.critical('Terminating backup job.')
#      job.add_error()
#      log.close()
#      raise BackupError('f5backup_lib.py: Can\'t get credentials from DB - %s' % e)
   
   # Get backup settings from DB
   log.debug('Getting backup settings from DB.')
   dbc.execute("SELECT NAME,VALUE FROM BACKUP_SETTINGS_INT")
   backup_config = dict(dbc.fetchall())
   
##   # Get list of devices
   devices = []
   if args.device:
      log.debug('Getting entered Device(s) from DB.')
      for device_name in dict.fromkeys(args.device):
         dbc.execute("SELECT ID,NAME,IP,CID_TIME FROM DEVICES WHERE NAME = ?",(device_name,))
         row = dbc.fetchone()
         if row is None:
            log.warning(f'Device {device_name} not found in DB.')
            continue
         devices.append({'id': row[0], 'name': row[1], 'ip': row[2], 'cid': row[3]})   
   else:
      log.debug('Getting list of devices.')
      dbc.execute("SELECT ID,NAME,IP,CID_TIME FROM DEVICES WHERE IS_ENABLED = 1")
      devices = [ {'id' : idn, 'name' : name, 'ip' : ip, 'cid': cid} for idn, name, ip, cid in dbc.fetchall() ]

   if not devices:
      log.critical('No devices found to backup.')
      log.close()
      raise BackupError('No devices found to backup.')
   
   # Write number of devices to log DB
   num_devices = len(devices)
   log.info('There are %d devices to backup.' % num_devices)
   try:
      log.debug('Updating device count in DB.')
      dbc.execute('UPDATE JOBS SET DEVICE_TOTAL = ? WHERE ID = ?',(num_devices,job_id))
      db.commit()
   except:
      e = sys.exc_info()[1]
      log.error('Can\'t update DB: num_devices - %s' % e )   
      job.add_error()
   del num_devices
   
   # Loop through devices
   for dev in devices:
      # Create device folder if it does not exist
      try:
         os.mkdir('%s/devices/%s' % (sys.path[0],dev['name']),0o775)
      except OSError as e:
         # If error is not from existing file errno 17
         if e.errno != 17: 
            log.error('Cannot create device archive folder for %s - %s. Skipping to next device' % 
                                                                                       (dev['name'],
                                                                                       e) 
                                                                                       )
            job.add_error(str(dev['id']))
            continue
      else:
         log.debug('Created device directory %s/devices/%s' % (sys.path[0],dev['name']))

      # Get credentials from DB
      log.debug('Retrieving credentials for %s from DB.' % dev['name'])
      try:
         creds = job.getcreds(dev['name'])
      except:
         e = sys.exc_info()[1]
         log.error('f5backup_lib.py: Can\'t get credentials from DB - %s' % e)
         job.add_error(str(dev['id']) )
         continue

      # Get IP for device or keep hostname if NULL
      ip = dev['name'] if dev['ip'] == 'NULL' else dev['ip']
      
      # create connection object
      try:
         log.debug('Connecting to %s.' % dev['name'])
         F5 = iControlREST(host=ip, username=creds['name'], password=creds['passwd'], verify_ssl=False, timeout=F5Timeout)
      except:
         e = sys.exc_info()[1]
         log.error('Unable to connect to %s - %s' % (dev['name'],e) )
         job.add_error(str(dev['id']) )
         continue

      # Get device info
      log.debug('Getting device info for %s.' % dev['name'])
      try:
         job.dev_info(F5,dev['id'])
      except:
         e = sys.exc_info()[1]
         log.error('Unable to connect to %s - %s' % (dev['name'],e) )
         job.add_error(str(dev['id']) )
         continue
      
      # Get CID from device
      log.debug('Getting CID from device %s.' % dev['name'])
      try:
         cid = F5.get_config_change_id()
      except:
         e = sys.exc_info()[1]
         log.error('Unable to connect to %s - %s' % (dev['name'],e) )
         job.add_error(str(dev['id']) )
         continue
      
      # Compare old cid time to new cid time
      if cid == dev['cid']:
         log.info('CID times match for %s. Configuration unchanged. Skipping download.' % dev['name'])
      else:
         # Make device create UCS file, 
         try:
            log.info('CID times do not match for %s. Old - %d, New - %d. Creating new backup file.' % (dev['name'],dev['cid'],cid))
            F5.create_ucs(filename='configbackup.ucs')
         except:
            e = sys.exc_info()[1]
            log.error('Create file failed for %s - %s' % (dev['name'],e) )
            job.add_error(str(dev['id']) )
            continue
 
         # Download UCS file, Disconnect session, Write new cid time to DB
         try:
            log.debug('UCS File Created, Downloading...')
            dbytes = F5.download_ucs(
               filename='configbackup.ucs',
               destination='%s/devices/%s/%s-%s-backup.ucs' % (sys.path[0], 
                              dev['name'],date,dev['name'])
            )
            log.info('Downloaded UCS file for %s - %d bytes.' % (dev['name'],dbytes))
            db.execute('''UPDATE DEVICES SET CID_TIME = ?, 
                     LAST_DATE = ? WHERE ID = ?''', (cid,int(time.time()),dev['id']))
            db.commit()
         except:
            e = sys.exc_info()[1]
            log.error('File download failed for %s - %s' % (dev['name'],e) )
            job.add_error(str(dev['id']) )
            continue
      
      # Get cert info 
      log.debug('Reconciling certs for %s.' % dev['name'])
      try:
         job.reconcile_certs(F5,dev['id'])
         log.debug('Cert reconciliation complete.')
      except:
         e = sys.exc_info()[1]
         log.error('Cert reconciliation failed for %s - %s' % (dev['name'],e) )
         job.add_error(str(dev['id']))
         continue
      
      # Update DB with new complete count
      log.debug('Updating DB with complete count - %s.' % dev['name'])
      dev_complete += 1
      try:
         dbc.execute('UPDATE JOBS SET DEVICE_COMPLETE = ? WHERE ID = ?', (dev_complete,job_id) )
         db.commit()
      except:
         e = sys.exc_info()[1]
         log.error('Can\'t update DB: dev_complete - %s' % e )
         job.add_error(str(dev['id']))
   
   # ---- End of device loop ------
   
   # Clear creds & key
   creds = None
   cryptokey = None
   
   #  Add deletion note to log file
   log.info('Cleaning up DB, log and UCS files.')
   
   # Keep only the number of UCS files specified by UCS_ARCHIVE_SIZE and write deletion to log
   job.clean_archive(backup_config['UCS_ARCHIVE_SIZE'])
   
   # Insert files names into DB
   job.ucs_db(devices)
   
   # Keep only the number of log files specified by LOG_ARCHIVE_SIZE and write deletion to log
   job.clean_logs(backup_config['LOG_ARCHIVE_SIZE'])
   
   # Clean jobs logs from DB
   job.clean_jobdb(backup_config['LOG_ARCHIVE_SIZE'])
   
   log.debug('File cleanup finished.')
   
   # Mark job as complete in DB
   db.execute('UPDATE JOBS SET COMPLETE = 1 WHERE ID = %d' % job_id)
   db.commit()
   
   # Close DB connection
   log.debug('Closing DB connection.')
   db.close()
   
   # All done, close log file
   log.info('Backup job completed.')
   
   # Clear objects
   if not inlog:
      log.close()
      del log
   del job,date,dbc,db

   return job_id
