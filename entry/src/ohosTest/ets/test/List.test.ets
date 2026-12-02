import abilityTest from './Ability.test';
import cryptoTest from './Crypto.test';

export default function testsuite() {
  abilityTest();
  // 原生加密单独在设备测试运行，避免 Previewer 的空实现导致误判。
  cryptoTest();
}
