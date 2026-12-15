// Test, build and deploy the diabetes prediction stack on the Minikube
// profile "diabetes". Stage logic is in scripts/ci.sh so each stage can also
// run by hand. Set RETRAIN to also run the Kubeflow pipeline, promote the new
// model if it passes the quality gate, and roll the model servers.
pipeline {
  agent any

  options {
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '20'))
    timeout(time: 90, unit: 'MINUTES')
  }

  parameters {
    booleanParam(name: 'RETRAIN', defaultValue: false,
                 description: 'Run the Kubeflow training pipeline and promote the new model')
  }

  triggers {
    pollSCM('H/5 * * * *')
  }

  environment {
    KUBE_CONTEXT = 'diabetes'
    PIP_DISABLE_PIP_VERSION_CHECK = '1'
  }

  stages {
    stage('Preflight') {
      steps { sh 'scripts/ci.sh preflight' }
    }
    stage('Setup') {
      steps { sh 'scripts/ci.sh setup' }
    }
    stage('Test') {
      steps { sh 'scripts/ci.sh test' }
    }
    stage('Build') {
      steps { sh 'scripts/ci.sh build' }
    }
    stage('Deploy') {
      steps { sh 'scripts/ci.sh deploy' }
    }
    stage('Retrain') {
      when { expression { params.RETRAIN } }
      steps { sh 'scripts/ci.sh retrain' }
    }
    stage('Smoke test') {
      steps { sh 'scripts/ci.sh smoke' }
    }
  }

  post {
    always {
      archiveArtifacts artifacts: 'reports/**', allowEmptyArchive: true, fingerprint: true
    }
  }
}
